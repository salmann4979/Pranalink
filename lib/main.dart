import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart'
    show kIsWeb, defaultTargetPlatform, TargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart'
    show
        CameraFit,
        FlutterMap,
        MapController,
        MapOptions,
        Marker,
        MarkerLayer,
        Polyline,
        PolylineLayer,
        TileLayer;
import 'package:geolocator/geolocator.dart'
    show
        Geolocator,
        LocationAccuracy,
        LocationPermission,
        LocationSettings,
        Position;
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart' show LatLng;

void main() => runApp(const AmbulanceApp());

class ApiError implements Exception {
  final int status;
  final String message;
  ApiError(this.status, this.message);
}

/// Shared state, now backed by the PranaLink Python backend.
/// Later, replace _tick() with data from Firebase / ESP32.
class Sim extends ChangeNotifier {
  double? hr, sp, tp, sy, di;
  bool sent = false, ready = false;
  int eta = 720;
  String name = 'Ravi Kumar', age = '54', complaint = 'Chest pain';
  String hospital = hospitalLabel(kHospitals[0]);
  String viewing = hospitalLabel(kHospitals[0]);
  final List<String> log = [];

  Sim() {
    Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    Timer.periodic(const Duration(seconds: 5), (_) => _sendLocation());
  }

  String get status {
    if (hr == null && sp == null && tp == null && sy == null && di == null)
      return 'No sensor data';
    if ((sp != null && sp! < 90) ||
        (hr != null && (hr! > 130 || hr! < 45)) ||
        (sy != null && sy! < 85))
      return 'Critical';
    if ((sp != null && sp! < 94) ||
        (hr != null && (hr! > 110 || hr! < 55)) ||
        (tp != null && tp! >= 38) ||
        (sy != null && sy! > 160))
      return 'Attention';
    return 'Available';
  }

  // ---------- backend connection ----------
  /// Where the backend is. Change the port/address here, or run with
  /// --dart-define=SERVER_URL=https://your-server.example.com
  static String defaultUrl() {
    const fromEnv = String.fromEnvironment('SERVER_URL');
    if (fromEnv.isNotEmpty) return fromEnv;
    return (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)
        ? 'http://10.0.2.2:8001' // Android emulator -> host Mac
        : 'http://127.0.0.1:8001'; // macOS / iOS simulator / local web
  }

  String baseUrl = defaultUrl();
  String? token;
  int? tripId;
  String? error;
  bool _busy = false;
  bool _paramedic = true;

  // ---------- live tracking ----------
  double? aLat, aLng; // ambulance position
  double? hLat, hLng; // hospital position
  bool hExact = true; // false = approximate (district centre)
  double? distanceKm;
  List<LatLng> track = [];
  bool shareGps = false;
  String? gpsNote;
  bool _gpsBusy = false;
  int _trackN = 0;

  void setShareGps(bool v) {
    shareGps = v;
    gpsNote = null;
    notifyListeners();
  }

  Future<Position?> _gps() async {
    try {
      if (!await Geolocator.isLocationServiceEnabled()) {
        gpsNote = 'Turn on location services.';
        return null;
      }
      var perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.denied) {
        perm = await Geolocator.requestPermission();
      }
      if (perm == LocationPermission.denied ||
          perm == LocationPermission.deniedForever) {
        gpsNote = 'Location permission is off for this app.';
        return null;
      }
      final p = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 8),
        ),
      );
      gpsNote = null;
      return p;
    } catch (_) {
      gpsNote = 'Could not read the GPS position.';
      return null;
    }
  }

  /// Driver phone -> backend, every 5 seconds, only when "Use phone GPS" is on.
  Future<void> _sendLocation() async {
    if (!_paramedic || tripId == null || !shareGps || _gpsBusy) return;
    _gpsBusy = true;
    final p = await _gps();
    if (p != null) {
      try {
        await _req(
          'POST',
          '/trips/$tripId/location',
          body: {
            'lat': p.latitude,
            'lng': p.longitude,
            if (p.speed >= 0) 'speed': p.speed * 3.6,
          },
        );
      } catch (_) {}
    }
    _gpsBusy = false;
    notifyListeners();
  }

  /// Hospital saves its exact position from this device's GPS.
  Future<String> setHospitalLocation() async {
    final p = await _gps();
    if (p == null) return gpsNote ?? 'Could not get the location.';
    try {
      await _req(
        'POST',
        '/hospital/location',
        body: {'lat': p.latitude, 'lng': p.longitude},
      );
      return 'Hospital location saved.';
    } on ApiError catch (e) {
      return e.message;
    } catch (_) {
      return 'Cannot reach the server.';
    }
  }

  Future<void> _loadTrack() async {
    if (tripId == null || _trackN++ % 3 != 0) return;
    final pts = await _req('GET', '/trips/$tripId/track?limit=300') as List;
    track = pts
        .map(
          (p) => LatLng(
            (p['lat'] as num).toDouble(),
            (p['lng'] as num).toDouble(),
          ),
        )
        .toList();
  }

  Future<dynamic> _req(
    String method,
    String path, {
    Map<String, dynamic>? body,
    bool auth = true,
  }) async {
    final uri = Uri.parse('$baseUrl$path');
    final headers = {
      'Content-Type': 'application/json',
      if (auth && token != null) 'Authorization': 'Bearer $token',
    };
    final res =
        await (method == 'GET'
                ? http.get(uri, headers: headers)
                : http.post(
                    uri,
                    headers: headers,
                    body: jsonEncode(body ?? {}),
                  ))
            .timeout(const Duration(seconds: 6));
    final data = res.body.isEmpty ? null : jsonDecode(res.body);
    if (res.statusCode >= 400) {
      final d = data is Map ? data['detail'] : null;
      final msg = d is String
          ? d
          : (d is List && d.isNotEmpty && d.first is Map
                ? '${(d.first as Map)['msg']}'
                : 'Request failed (${res.statusCode})');
      throw ApiError(res.statusCode, msg);
    }
    return data;
  }

  /// Returns null on success, or an error message.
  Future<String?> login(
    bool paramedic,
    String username,
    String password,
  ) async {
    try {
      final r = await _req(
        'POST',
        '/auth/login',
        body: {
          'role': paramedic ? 'paramedic' : 'hospital',
          'username': username,
          'password': password,
        },
        auth: false,
      );
      token = r['token'] as String;
      if (!paramedic && r['hospital_name'] != null)
        viewing = '${r['hospital_name']}';
      _admin = false;
      _paramedic = paramedic;
      _clearTrip();
      error = null;
      notifyListeners();
      return null;
    } on ApiError catch (e) {
      return e.message;
    } catch (_) {
      return 'Cannot reach the server at $baseUrl';
    }
  }

  /// Driver sign-up. Returns null on success, or an error message.
  Future<String?> register(
    String name,
    String phone,
    String vehicle,
    String password,
  ) async {
    try {
      await _req(
        'POST',
        '/drivers/register',
        body: {
          'driver_name': name,
          'phone': phone,
          'vehicle_no': vehicle,
          'password': password,
        },
        auth: false,
      );
      return null;
    } on ApiError catch (e) {
      return e.message;
    } catch (_) {
      return 'Cannot reach the server at $baseUrl';
    }
  }

  Future<String?> registerHospital(
    String name,
    String email,
    String phone,
    String district,
    String address,
    String password,
  ) async {
    try {
      await _req(
        'POST',
        '/hospitals/register',
        body: {
          'name': name.trim(),
          'email': email.trim(),
          'phone': phone.trim(),
          'district': district.trim(),
          'address': address.trim(),
          'password': password,
        },
        auth: false,
      );
      return null;
    } on ApiError catch (e) {
      return e.message;
    } catch (_) {
      return 'Cannot reach the server at $baseUrl';
    }
  }

  // ---------- admin (panel lives inside the app) ----------
  bool _admin = false;

  /// Admin sign-in. Returns null on success, or an error message.
  Future<String?> loginAdmin(String password) async {
    try {
      final r = await _req(
        'POST',
        '/auth/admin-login',
        body: {'password': password},
        auth: false,
      );
      token = r['token'] as String;
      _admin = true;
      _paramedic = false;
      _clearTrip();
      error = null;
      notifyListeners();
      return null;
    } on ApiError catch (e) {
      return e.message;
    } catch (_) {
      return 'Cannot reach the server at $baseUrl';
    }
  }

  /// Plain API call used by the admin screens (throws ApiError).
  Future<dynamic> adminCall(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) => _req(method, path, body: body);

  void logout() {
    token = null;
    _admin = false;
    _clearTrip();
    notifyListeners();
  }

  void _clearTrip() {
    tripId = null;
    sent = false;
    ready = false;
    eta = 0;
    log.clear();
    aLat = aLng = hLat = hLng = distanceKm = null;
    track = [];
    hr = sp = tp = sy = di = null;
  }

  void _apply(Map<String, dynamic> t) {
    tripId = t['id'] as int;
    name = '${t['patient_name']}';
    age = '${t['age']}';
    complaint = '${t['complaint'] ?? ''}';
    hospital = '${t['hospital']}';
    sent = true;
    ready = t['ready'] == true;
    eta = t['eta_seconds'] as int;
    final v = t['latest'];
    if (v is Map) {
      hr = (v['hr'] as num?)?.toDouble();
      sp = (v['spo2'] as num?)?.toDouble();
      tp = (v['temp'] as num?)?.toDouble();
      sy = (v['sbp'] as num?)?.toDouble();
      di = (v['dbp'] as num?)?.toDouble();
    } else {
      hr = sp = tp = sy = di = null;
    }
    final loc = t['location'];
    if (loc is Map) {
      aLat = (loc['lat'] as num).toDouble();
      aLng = (loc['lng'] as num).toDouble();
    } else {
      aLat = aLng = null;
    }
    final hl = t['hospital_location'];
    if (hl is Map) {
      hLat = (hl['lat'] as num).toDouble();
      hLng = (hl['lng'] as num).toDouble();
      hExact = hl['exact'] == true;
    } else {
      hLat = hLng = null;
    }
    distanceKm = (t['distance_km'] as num?)?.toDouble();
    String two(int x) => x.toString().padLeft(2, '0');
    log
      ..clear()
      ..addAll(
        (t['events'] as List).map((e) {
          final d = DateTime.fromMillisecondsSinceEpoch(
            ((e['ts'] as num) * 1000).round(),
          );
          return '${two(d.hour)}:${two(d.minute)}:${two(d.second)}  ${e['text']}';
        }),
      );
  }

  /// Runs every second: pulls the latest trip and vitals from the backend.
  Future<void> _tick() async {
    if (token == null || _admin || _busy) return;
    _busy = true;
    try {
      if (_paramedic) {
        if (tripId != null) {
          _apply(await _req('GET', '/trips/$tripId') as Map<String, dynamic>);
        }
      } else {
        final list = await _req('GET', '/trips') as List;
        if (list.isEmpty) {
          _clearTrip();
        } else {
          _apply(list.first as Map<String, dynamic>);
        }
      }
      await _loadTrack();
      error = null;
    } on ApiError catch (e) {
      error = e.status == 401
          ? 'Session expired. Sign out and sign in again.'
          : e.message;
    } catch (_) {
      error = 'Cannot reach the server';
    }
    _busy = false;
    notifyListeners();
  }

  Future<void> _act(String path, [Map<String, dynamic>? body]) async {
    try {
      await _req('POST', path, body: body);
      error = null;
    } on ApiError catch (e) {
      error = e.message;
    } catch (_) {
      error = 'Cannot reach the server';
    }
    notifyListeners();
    await _tick();
  }

  void addLog(String text) {
    final n = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    log.insert(0, '${two(n.hour)}:${two(n.minute)}:${two(n.second)}  $text');
  }

  Future<void> sendAlert() async {
    try {
      final t = await _req(
        'POST',
        '/trips',
        body: {
          'patient_name': name.isEmpty ? 'Unknown' : name,
          'age': int.tryParse(age) ?? 0,
          'complaint': complaint,
          'hospital': hospital,
        },
      );
      _apply(t as Map<String, dynamic>);
      error = null;
    } on ApiError catch (e) {
      error = e.message;
    } catch (_) {
      error = 'Cannot reach the server';
    }
    notifyListeners();
  }

  Future<void> prepareRoom() => _act('/trips/$tripId/ready');

  Future<void> completeTrip() async {
    final id = tripId;
    if (id == null) return;
    await _act('/trips/$id/complete');
    _clearTrip();
    notifyListeners();
  }

  void setHospital(String h) {
    hospital = h;
    notifyListeners();
  }

  void setViewing(String h) {
    viewing = h;
    notifyListeners();
  }
}

final sim = Sim();

Color statusColor(String s) => switch (s) {
  'Critical' => const Color(0xFFB91C1C),
  'Attention' => const Color(0xFFB45309),
  'No sensor data' => const Color(0xFF64748B),
  _ => const Color(0xFF15803D),
};

String mmss(int s) =>
    '${(s ~/ 60).toString().padLeft(2, '0')}:${(s % 60).toString().padLeft(2, '0')}';

class AmbulanceApp extends StatelessWidget {
  const AmbulanceApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'PranaLink',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorSchemeSeed: const Color(0xFF0F766E),
      useMaterial3: true,
    ),
    home: const SplashPage(),
  );
}

class Home extends StatefulWidget {
  final bool paramedic;
  final String me; // hospital label (hospital role)
  const Home({super.key, required this.paramedic, required this.me});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  int tab = 0;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('PranaLink'),
      actions: [
        IconButton(
          tooltip: 'Sign out',
          icon: const Icon(Icons.logout),
          onPressed: () {
            sim.logout();
            Navigator.of(context).pushReplacement(fadeRoute(const LoginPage()));
          },
        ),
      ],
    ),
    body: AnimatedSwitcher(
      duration: const Duration(milliseconds: 300),
      child: tab == 0
          ? ListenableBuilder(
              key: const ValueKey('main'),
              listenable: sim,
              builder: (_, __) => SafeArea(
                child: ListView(
                  padding: const EdgeInsets.all(16),
                  children: widget.paramedic
                      ? _paramedic(context)
                      : _hospital(),
                ),
              ),
            )
          : DirectoryBody(
              key: const ValueKey('dir'),
              canSelect: widget.paramedic,
              onSelect: (label) {
                sim.setHospital(label);
                setState(() => tab = 0);
              },
            ),
    ),
    bottomNavigationBar: NavigationBar(
      selectedIndex: tab,
      onDestinationSelected: (i) => setState(() => tab = i),
      destinations: [
        NavigationDestination(
          icon: Icon(
            widget.paramedic
                ? Icons.medical_services_outlined
                : Icons.notifications_active_outlined,
          ),
          label: widget.paramedic ? 'Patient trip' : 'Incoming',
        ),
        const NavigationDestination(
          icon: Icon(Icons.local_hospital_outlined),
          label: 'Kerala hospitals',
        ),
      ],
    ),
  );

  // ---------- Paramedic screen ----------
  List<Widget> _paramedic(BuildContext context) => [
    _monitor(),
    const SizedBox(height: 12),
    const LiveMapCard(),
    const SizedBox(height: 12),
    Card(
      child: ListTile(
        title: Text('Route to hospital   ETA ${mmss(sim.eta)}'),
        subtitle: Text(
          !sim.sent
              ? 'Send an alert so the hospital can prepare.'
              : sim.ready
              ? 'Hospital is ready for arrival.'
              : 'Alert sent. Waiting for the hospital.',
        ),
      ),
    ),
    const SizedBox(height: 12),
    Text('Patient', style: Theme.of(context).textTheme.titleMedium),
    const SizedBox(height: 8),
    TextFormField(
      initialValue: sim.name,
      decoration: const InputDecoration(
        labelText: 'Name',
        border: OutlineInputBorder(),
      ),
      onChanged: (v) => sim.name = v,
    ),
    const SizedBox(height: 10),
    TextFormField(
      initialValue: sim.age,
      keyboardType: TextInputType.number,
      decoration: const InputDecoration(
        labelText: 'Age',
        border: OutlineInputBorder(),
      ),
      onChanged: (v) => sim.age = v,
    ),
    const SizedBox(height: 10),
    TextFormField(
      initialValue: sim.complaint,
      decoration: const InputDecoration(
        labelText: 'Complaint',
        border: OutlineInputBorder(),
      ),
      onChanged: (v) => sim.complaint = v,
    ),
    const SizedBox(height: 14),
    SwitchListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('Use phone GPS (real ambulance)'),
      subtitle: Text(
        sim.gpsNote ??
            (sim.shareGps
                ? 'Sending real phone GPS every 5 seconds while a trip is active.'
                : 'Enable to share this device’s real GPS location.'),
      ),
      value: sim.shareGps,
      onChanged: sim.setShareGps,
    ),
    const Text('Destination hospital'),
    const SizedBox(height: 6),
    OutlinedButton.icon(
      icon: const Icon(Icons.local_hospital_outlined),
      label: Align(alignment: Alignment.centerLeft, child: Text(sim.hospital)),
      onPressed: sim.sent
          ? null
          : () async {
              final h = await pickHospital(context, sim.hospital);
              if (h != null) sim.setHospital(h);
            },
    ),
    const SizedBox(height: 10),
    FilledButton(
      onPressed: sim.sent ? null : sim.sendAlert,
      child: Text(sim.sent ? 'Alert sent' : 'Send alert to hospital'),
    ),
    if (sim.sent)
      Padding(
        padding: const EdgeInsets.only(top: 8),
        child: OutlinedButton(
          onPressed: sim.completeTrip,
          child: const Text('Complete trip (handover done)'),
        ),
      ),
    if (sim.error != null)
      Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(sim.error!, style: const TextStyle(color: Colors.red)),
      ),
  ];

  // ---------- Hospital screen ----------
  List<Widget> _hospital() {
    final picker = ListTile(
      leading: const Icon(Icons.local_hospital),
      title: Text(sim.viewing),
      subtitle: const Text('Signed in hospital'),
      trailing: IconButton(
        tooltip:
            'Save this hospital\'s exact location (use only at the hospital)',
        icon: const Icon(Icons.my_location),
        onPressed: () async {
          final msg = await sim.setHospitalLocation();
          if (mounted) {
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text(msg)));
          }
        },
      ),
    );
    if (!sim.sent ||
        sim.hospital.split(',').first.trim() !=
            sim.viewing.split(',').first.trim()) {
      return [
        picker,
        Padding(
          padding: const EdgeInsets.only(top: 60),
          child: Center(
            child: Text(
              'No ambulance on the way to ${sim.viewing}.\nAlerts for this hospital show up here.',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      ];
    }
    return [
      picker,
      const SizedBox(height: 12),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '${sim.name}, ${sim.age}',
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 18,
                    ),
                  ),
                  _pill(),
                ],
              ),
              Text('${sim.complaint} · to ${sim.hospital}'),
              const SizedBox(height: 8),
              Text(
                'Arrival in ${mmss(sim.eta)}',
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              Text(
                sim.ready
                    ? 'Emergency room is ready.'
                    : 'Emergency room not prepared yet.',
              ),
              const SizedBox(height: 10),
              FilledButton(
                onPressed: sim.ready ? null : sim.prepareRoom,
                child: Text(
                  sim.ready ? 'Room prepared' : 'Prepare emergency room',
                ),
              ),
            ],
          ),
        ),
      ),
      const SizedBox(height: 12),
      _monitor(),
      const SizedBox(height: 12),
      const LiveMapCard(),
      const SizedBox(height: 12),
      Text('Alert log', style: Theme.of(context).textTheme.titleMedium),
      for (final l in sim.log)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Text(l),
        ),
    ];
  }

  // ---------- Shared widgets ----------
  Widget _pill() => Container(
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
    decoration: BoxDecoration(
      color: statusColor(sim.status),
      borderRadius: BorderRadius.circular(99),
    ),
    child: Text(
      sim.status,
      style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
    ),
  );

  Widget _monitor() => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.sensors_off_outlined),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Patient monitoring',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
              _pill(),
            ],
          ),
          const SizedBox(height: 10),
          if (sim.hr == null &&
              sim.sp == null &&
              sim.tp == null &&
              sim.sy == null)
            const Text(
              'No sensor connected. Heart rate, SpO₂, temperature, blood pressure and ECG will appear here after the ESP32 / medical sensor is connected. No readings are simulated.',
              style: TextStyle(color: Colors.grey),
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (sim.hr != null)
                  _tile('Heart rate', sim.hr!.toStringAsFixed(0), 'bpm'),
                if (sim.sp != null)
                  _tile('SpO₂', sim.sp!.toStringAsFixed(0), '%'),
                if (sim.tp != null)
                  _tile('Temperature', sim.tp!.toStringAsFixed(1), '°C'),
                if (sim.sy != null || sim.di != null)
                  _tile(
                    'BP',
                    '${sim.sy?.toStringAsFixed(0) ?? '--'}/${sim.di?.toStringAsFixed(0) ?? '--'}',
                    'mmHg',
                  ),
              ],
            ),
        ],
      ),
    ),
  );

  Widget _tile(String label, String value, String unit) => Container(
    width: 150,
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      border: Border.all(color: const Color(0xFF1F3A2F)),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(color: Color(0xFF8FB7A3), fontSize: 12),
        ),
        Text(
          '$value $unit',
          style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
        ),
      ],
    ),
  );
}

// ---------- Kerala hospital directory ----------
class Hospital {
  final String name, place, district;
  final bool gov; // true = government, false = private
  const Hospital(this.name, this.place, this.district, this.gov);
}

const kDistricts = [
  'Thiruvananthapuram',
  'Kollam',
  'Pathanamthitta',
  'Alappuzha',
  'Kottayam',
  'Idukki',
  'Ernakulam',
  'Thrissur',
  'Palakkad',
  'Malappuram',
  'Kozhikode',
  'Wayanad',
  'Kannur',
  'Kasaragod',
];

// Major hospitals only (not every hospital in Kerala).
// Verify names and add more before real use, or load this list from Firestore.
const kHospitals = [
  // Thiruvananthapuram
  Hospital(
    'Government Medical College',
    'Medical College',
    'Thiruvananthapuram',
    true,
  ),
  Hospital(
    'General Hospital',
    'Thiruvananthapuram',
    'Thiruvananthapuram',
    true,
  ),
  Hospital(
    'Regional Cancer Centre',
    'Thiruvananthapuram',
    'Thiruvananthapuram',
    true,
  ),
  Hospital(
    'Sree Chitra Tirunal Institute (SCTIMST)',
    'Thiruvananthapuram',
    'Thiruvananthapuram',
    true,
  ),
  Hospital('KIMSHEALTH', 'Anayara', 'Thiruvananthapuram', false),
  Hospital('SUT Hospital', 'Pattom', 'Thiruvananthapuram', false),
  Hospital('Cosmopolitan Hospital', 'Pattom', 'Thiruvananthapuram', false),
  Hospital('Ananthapuri Hospital', 'Chacka', 'Thiruvananthapuram', false),
  Hospital(
    'Sree Gokulam Medical College',
    'Venjaramoodu',
    'Thiruvananthapuram',
    false,
  ),
  Hospital(
    'Dr. Somervell Memorial CSI Medical College',
    'Karakonam',
    'Thiruvananthapuram',
    false,
  ),
  // Kollam
  Hospital('Government Medical College', 'Parippally', 'Kollam', true),
  Hospital('District Hospital (Victoria)', 'Kollam', 'Kollam', true),
  Hospital('Travancore Medicity', 'Kollam', 'Kollam', false),
  Hospital('Meditrina Hospital', 'Kollam', 'Kollam', false),
  Hospital(
    'NS Memorial Institute of Medical Sciences',
    'Kollam',
    'Kollam',
    false,
  ),
  Hospital('Azeezia Medical College', 'Meyyanad', 'Kollam', false),
  // Pathanamthitta
  Hospital('Government Medical College', 'Konni', 'Pathanamthitta', true),
  Hospital('General Hospital', 'Pathanamthitta', 'Pathanamthitta', true),
  Hospital(
    'Pushpagiri Medical College Hospital',
    'Thiruvalla',
    'Pathanamthitta',
    false,
  ),
  Hospital(
    'Believers Church Medical College Hospital',
    'Thiruvalla',
    'Pathanamthitta',
    false,
  ),
  Hospital(
    'Mount Zion Medical College Hospital',
    'Adoor',
    'Pathanamthitta',
    false,
  ),
  // Alappuzha
  Hospital(
    'Government Medical College',
    'Vandanam, Alappuzha',
    'Alappuzha',
    true,
  ),
  Hospital('KVM Hospital', 'Cherthala', 'Alappuzha', false),
  // Kottayam
  Hospital('Government Medical College', 'Kottayam', 'Kottayam', true),
  Hospital('Caritas Hospital', 'Thellakom', 'Kottayam', false),
  Hospital('Mata Hospital', 'Kottayam', 'Kottayam', false),
  Hospital('Bharath Hospital', 'Kottayam', 'Kottayam', false),
  Hospital('Mar Sleeva Medicity', 'Palai', 'Kottayam', false),
  // Idukki
  Hospital('Government Medical College', 'Painavu', 'Idukki', true),
  Hospital('District Hospital', 'Thodupuzha', 'Idukki', true),
  // Ernakulam
  Hospital('Government Medical College', 'Kalamassery', 'Ernakulam', true),
  Hospital('General Hospital', 'Ernakulam', 'Ernakulam', true),
  Hospital(
    'Amrita Institute of Medical Sciences',
    'Ponekkara',
    'Ernakulam',
    false,
  ),
  Hospital('Aster Medcity', 'Cheranallur', 'Ernakulam', false),
  Hospital('VPS Lakeshore Hospital', 'Maradu', 'Ernakulam', false),
  Hospital('Rajagiri Hospital', 'Aluva', 'Ernakulam', false),
  Hospital('Lisie Hospital', 'Ernakulam', 'Ernakulam', false),
  Hospital('Medical Trust Hospital', 'Ernakulam', 'Ernakulam', false),
  Hospital('Renai Medicity', 'Palarivattom', 'Ernakulam', false),
  Hospital('Sunrise Hospital', 'Kakkanad', 'Ernakulam', false),
  Hospital('MOSC Medical College Hospital', 'Kolenchery', 'Ernakulam', false),
  // Thrissur
  Hospital('Government Medical College', 'Mulankunnathukavu', 'Thrissur', true),
  Hospital('Jubilee Mission Medical College', 'Thrissur', 'Thrissur', false),
  Hospital(
    'Amala Institute of Medical Sciences',
    'Amalanagar',
    'Thrissur',
    false,
  ),
  Hospital('Elite Mission Hospital', 'Koorkenchery', 'Thrissur', false),
  Hospital('West Fort Hi-Tech Hospital', 'Thrissur', 'Thrissur', false),
  Hospital('Aswini Hospital', 'Thrissur', 'Thrissur', false),
  // Palakkad
  Hospital('Government Medical College', 'Palakkad', 'Palakkad', true),
  Hospital('District Hospital', 'Palakkad', 'Palakkad', true),
  Hospital(
    'PK Das Institute of Medical Sciences',
    'Ottapalam',
    'Palakkad',
    false,
  ),
  Hospital('Karuna Medical College Hospital', 'Vilayodi', 'Palakkad', false),
  // Malappuram
  Hospital('Government Medical College', 'Manjeri', 'Malappuram', true),
  Hospital('KIMS Al Shifa Hospital', 'Perinthalmanna', 'Malappuram', false),
  Hospital(
    'MES Medical College Hospital',
    'Perinthalmanna',
    'Malappuram',
    false,
  ),
  Hospital('Moulana Hospital', 'Perinthalmanna', 'Malappuram', false),
  Hospital('Aster MIMS', 'Kottakkal', 'Malappuram', false),
  Hospital('Almas Hospital', 'Kottakkal', 'Malappuram', false),
  // Kozhikode
  Hospital('Government Medical College', 'Kozhikode', 'Kozhikode', true),
  Hospital('Baby Memorial Hospital', 'Kozhikode', 'Kozhikode', false),
  Hospital('Aster MIMS', 'Kozhikode', 'Kozhikode', false),
  Hospital('Meitra Hospital', 'Kozhikode', 'Kozhikode', false),
  Hospital('KMCT Medical College Hospital', 'Mukkam', 'Kozhikode', false),
  Hospital('Iqraa Hospital', 'Kozhikode', 'Kozhikode', false),
  // Wayanad
  Hospital('Government Medical College', 'Mananthavady', 'Wayanad', true),
  Hospital('DM WIMS Medical College Hospital', 'Meppadi', 'Wayanad', false),
  // Kannur
  Hospital('Government Medical College', 'Pariyaram', 'Kannur', true),
  Hospital('Malabar Cancer Centre', 'Thalassery', 'Kannur', true),
  Hospital('AKG Memorial Co-operative Hospital', 'Kannur', 'Kannur', false),
  Hospital('Aster MIMS', 'Kannur', 'Kannur', false),
  Hospital('Koyili Hospital', 'Kannur', 'Kannur', false),
  Hospital('Kannur Medical College Hospital', 'Anjarakandy', 'Kannur', false),
  // Kasaragod
  Hospital('Government Medical College', 'Badiadka', 'Kasaragod', true),
  Hospital('General Hospital', 'Kasaragod', 'Kasaragod', true),
];

String hospitalLabel(Hospital h) => '${h.name}, ${h.place}';

/// Returns the chosen hospital's label (name, place), or null if dismissed.
Future<String?> pickHospital(BuildContext context, String current) =>
    showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _Picker(current: current),
    );

class _Picker extends StatefulWidget {
  final String current;
  const _Picker({required this.current});
  @override
  State<_Picker> createState() => _PickerState();
}

class _PickerState extends State<_Picker> {
  String q = '';
  String? district; // null = all districts
  int type = 0; // 0 all, 1 government, 2 private

  @override
  Widget build(BuildContext context) {
    final list = kHospitals.where((h) {
      if (type == 1 && !h.gov) return false;
      if (type == 2 && h.gov) return false;
      if (district != null && h.district != district) return false;
      return '${h.name} ${h.place} ${h.district}'.toLowerCase().contains(
        q.toLowerCase(),
      );
    }).toList();
    return SizedBox(
      height: MediaQuery.of(context).size.height * .85,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          16,
          16,
          MediaQuery.of(context).viewInsets.bottom,
        ),
        child: Column(
          children: [
            TextField(
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: 'Search hospital, place or district',
                border: OutlineInputBorder(),
              ),
              onChanged: (v) => setState(() => q = v),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                for (final e in {
                  0: 'All',
                  1: 'Government',
                  2: 'Private',
                }.entries)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(e.value),
                      selected: type == e.key,
                      onSelected: (_) => setState(() => type = e.key),
                    ),
                  ),
              ],
            ),
            DropdownButton<String?>(
              isExpanded: true,
              value: district,
              hint: const Text('All districts'),
              items: [
                const DropdownMenuItem<String?>(
                  value: null,
                  child: Text('All districts'),
                ),
                for (final d in kDistricts)
                  DropdownMenuItem<String?>(value: d, child: Text(d)),
              ],
              onChanged: (d) => setState(() => district = d),
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: Text('${list.length} hospitals'),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: list.length,
                itemBuilder: (_, i) {
                  final h = list[i];
                  final label = hospitalLabel(h);
                  return ListTile(
                    selected: label == widget.current,
                    title: Text(h.name),
                    subtitle: Text('${h.place}, ${h.district}'),
                    trailing: Chip(label: Text(h.gov ? 'Govt' : 'Private')),
                    onTap: () => Navigator.pop(context, label),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ================= Splash, Login, Directory =================

Route<T> fadeRoute<T>(Widget page) => PageRouteBuilder<T>(
  pageBuilder: (_, __, ___) => page,
  transitionsBuilder: (_, a, __, c) => FadeTransition(opacity: a, child: c),
  transitionDuration: const Duration(milliseconds: 500),
);

class SplashPage extends StatefulWidget {
  const SplashPage({super.key});
  @override
  State<SplashPage> createState() => _SplashState();
}

class _SplashState extends State<SplashPage>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..repeat(reverse: true);

  @override
  void initState() {
    super.initState();
    Future.delayed(const Duration(milliseconds: 2200), () {
      if (mounted) {
        Navigator.of(context).pushReplacement(fadeRoute(const LoginPage()));
      }
    });
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: const Color(0xFF06201B),
    body: Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ScaleTransition(
            scale: Tween(
              begin: .9,
              end: 1.15,
            ).animate(CurvedAnimation(parent: _c, curve: Curves.easeInOut)),
            child: const Icon(
              Icons.favorite,
              size: 110,
              color: Color(0xFF14B8A6),
            ),
          ),
          const SizedBox(height: 16),
          const Text(
            'PranaLink',
            style: TextStyle(
              color: Color(0xFFD9FBE8),
              fontSize: 34,
              fontWeight: FontWeight.bold,
            ),
          ),
          const Text(
            'Every second counts',
            style: TextStyle(color: Color(0xFF8FD5C2)),
          ),
        ],
      ),
    ),
  );
}

class LoginPage extends StatefulWidget {
  const LoginPage({super.key});
  @override
  State<LoginPage> createState() => _LoginState();
}

class _LoginState extends State<LoginPage> with TickerProviderStateMixin {
  late final AnimationController _bg = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 3),
  )..repeat();
  late final AnimationController _shake = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 450),
  );
  bool paramedic = true, admin = false, hide = true, loading = false;
  String? error;
  String hospital = hospitalLabel(kHospitals[0]);
  final id = TextEditingController(), pw = TextEditingController();

  @override
  void dispose() {
    _bg.dispose();
    _shake.dispose();
    id.dispose();
    pw.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    setState(() {
      error = null;
      loading = true;
    });
    final err = admin
        ? await sim.loginAdmin(pw.text)
        : await sim.login(
            paramedic,
            id.text.trim().isNotEmpty ? id.text.trim() : hospital,
            pw.text,
          );
    if (!mounted) return;
    if (err != null) {
      setState(() {
        error = err;
        loading = false;
      });
      _shake.forward(from: 0);
      return;
    }
    if (admin) {
      Navigator.of(context).pushReplacement(fadeRoute(const AdminHome()));
      return;
    }
    if (!paramedic) sim.setViewing(sim.viewing);
    Navigator.of(context)
        .pushReplacement(fadeRoute(Home(paramedic: paramedic, me: hospital)));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Stack(
      children: [
        Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF06201B), Color(0xFF0F766E)],
            ),
          ),
        ),
        const SizedBox.shrink(),
        SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: TweenAnimationBuilder<double>(
                tween: Tween(begin: 0, end: 1),
                duration: const Duration(milliseconds: 700),
                curve: Curves.easeOutCubic,
                builder: (_, v, child) => Opacity(
                  opacity: v,
                  child: Transform.translate(
                    offset: Offset(0, 40 * (1 - v)),
                    child: child,
                  ),
                ),
                child: AnimatedBuilder(
                  animation: _shake,
                  builder: (_, child) => Transform.translate(
                    offset: Offset(
                      sin(_shake.value * pi * 4) * 10 * (1 - _shake.value),
                      0,
                    ),
                    child: child,
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 400),
                    child: Card(
                      child: Padding(
                        padding: const EdgeInsets.all(22),
                        child: _form(context),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );

  Widget _form(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Row(
        children: [
          Icon(Icons.favorite, color: Color(0xFF14B8A6)),
          SizedBox(width: 8),
          Text(
            'PranaLink',
            style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
          ),
        ],
      ),
      const SizedBox(height: 4),
      const Text('Sign in to continue'),
      const SizedBox(height: 14),
      SegmentedButton<int>(
        showSelectedIcon: false,
        segments: const [
          ButtonSegment(value: 0, label: Text('Paramedic')),
          ButtonSegment(value: 1, label: Text('Hospital')),
          ButtonSegment(value: 2, label: Text('Admin')),
        ],
        selected: {admin ? 2 : (paramedic ? 0 : 1)},
        onSelectionChanged: (s) => setState(() {
          admin = s.first == 2;
          paramedic = s.first == 0;
          error = null;
          pw.clear();
        }),
      ),
      const SizedBox(height: 14),
      AnimatedSwitcher(
        duration: const Duration(milliseconds: 300),
        child: admin
            ? const SizedBox.shrink(key: ValueKey('none'))
            : paramedic
            ? TextField(
                key: const ValueKey('id'),
                controller: id,
                decoration: const InputDecoration(
                  labelText: 'Vehicle number',
                  hintText: 'KL-01-AB-1234',
                  border: OutlineInputBorder(),
                ),
              )
            : TextField(
                key: const ValueKey('hospEmail'),
                controller: id,
                keyboardType: TextInputType.emailAddress,
                decoration: const InputDecoration(
                  labelText: 'Registered hospital email',
                  hintText: 'hospital@example.com',
                  border: OutlineInputBorder(),
                ),
              ),
      ),
      const SizedBox(height: 12),
      TextField(
        controller: pw,
        obscureText: hide,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          labelText: 'Password',
          border: const OutlineInputBorder(),
          suffixIcon: IconButton(
            icon: Icon(hide ? Icons.visibility : Icons.visibility_off),
            onPressed: () => setState(() => hide = !hide),
          ),
        ),
      ),
      if (error != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(error!, style: const TextStyle(color: Colors.red)),
        ),
      const SizedBox(height: 14),
      SizedBox(
        width: double.infinity,
        child: FilledButton(
          onPressed: loading ? null : _submit,
          child: loading
              ? const SizedBox(
                  height: 18,
                  width: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text('Sign in'),
        ),
      ),
      if (paramedic && !admin)
        Center(
          child: TextButton(
            onPressed: () => Navigator.of(context)
                .push(MaterialPageRoute(builder: (_) => const RegisterPage())),
            child: const Text('New driver? Register here'),
          ),
        ),
      if (!paramedic && !admin)
        Center(
          child: TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const HospitalRegisterPage()),
            ),
            child: const Text('Register your hospital'),
          ),
        ),
      const SizedBox(height: 4),
      Text(
        admin
            ? 'Admin password (set on the server as ADMIN_PASSWORD).'
            : paramedic
            ? 'Sign in with your vehicle number. New drivers can sign in after the admin approves.'
            : 'Sign in using the hospital email and password used during registration',
        style: const TextStyle(fontSize: 13),
      ),
    ],
  );
}

class HospitalRegisterPage extends StatefulWidget {
  const HospitalRegisterPage({super.key});
  @override
  State<HospitalRegisterPage> createState() => _HospitalRegisterPageState();
}

class _HospitalRegisterPageState extends State<HospitalRegisterPage> {
  final name = TextEditingController(),
      email = TextEditingController(),
      phone = TextEditingController(),
      district = TextEditingController(),
      address = TextEditingController(),
      password = TextEditingController(),
      confirm = TextEditingController();
  bool busy = false, complete = false, hide = true;
  String? error;
  @override
  void dispose() {
    for (final c in [
      name,
      email,
      phone,
      district,
      address,
      password,
      confirm,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> submit() async {
    if ([
      name,
      email,
      phone,
      district,
      address,
      password,
      confirm,
    ].any((c) => c.text.trim().isEmpty)) {
      setState(() => error = 'Please complete every field.');
      return;
    }
    if (password.text.length < 8 || password.text != confirm.text) {
      setState(
        () => error = 'Use an 8+ character password and confirm it correctly.',
      );
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    final e = await sim.registerHospital(
      name.text,
      email.text,
      phone.text,
      district.text,
      address.text,
      password.text,
    );
    if (!mounted) return;
    setState(() {
      busy = false;
      error = e;
      complete = e == null;
    });
  }

  Widget field(
    TextEditingController c,
    String label, {
    TextInputType? type,
    bool secret = false,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: TextField(
      controller: c,
      keyboardType: type,
      obscureText: secret && hide,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
        suffixIcon: secret
            ? IconButton(
                icon: Icon(hide ? Icons.visibility : Icons.visibility_off),
                onPressed: () => setState(() => hide = !hide),
              )
            : null,
      ),
    ),
  );
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Hospital registration')),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: complete
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.check_circle,
                          color: Colors.green,
                          size: 60,
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          'Hospital registered successfully. You can sign in now.',
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 16),
                        FilledButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('Back to login'),
                        ),
                      ],
                    )
                  : Column(
                      children: [
                        field(name, 'Hospital name'),
                        field(
                          email,
                          'Official email',
                          type: TextInputType.emailAddress,
                        ),
                        field(phone, 'Phone', type: TextInputType.phone),
                        field(district, 'District'),
                        field(address, 'Full address'),
                        field(
                          password,
                          'Password (minimum 8 characters)',
                          secret: true,
                        ),
                        field(confirm, 'Confirm password', secret: true),
                        if (error != null)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Text(
                              error!,
                              style: const TextStyle(color: Colors.red),
                            ),
                          ),
                        SizedBox(
                          width: double.infinity,
                          child: FilledButton(
                            onPressed: busy ? null : submit,
                            child: busy
                                ? const CircularProgressIndicator()
                                : const Text('Register hospital'),
                          ),
                        ),
                      ],
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

class DirectoryBody extends StatefulWidget {
  final bool canSelect;
  final void Function(String label) onSelect;
  const DirectoryBody({
    super.key,
    required this.canSelect,
    required this.onSelect,
  });
  @override
  State<DirectoryBody> createState() => _DirState();
}

class _DirState extends State<DirectoryBody> {
  String q = '';
  int type = 0; // 0 all, 1 government, 2 private
  String? district;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: sim,
    builder: (_, __) {
      final list = kHospitals.where((h) {
        if (type == 1 && !h.gov) return false;
        if (type == 2 && h.gov) return false;
        if (district != null && h.district != district) return false;
        return '${h.name} ${h.place} ${h.district}'.toLowerCase().contains(
          q.toLowerCase(),
        );
      }).toList();
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
            child: TextField(
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search),
                hintText: 'Search hospital, place or district',
                border: OutlineInputBorder(),
              ),
              onChanged: (v) => setState(() => q = v),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                for (final e in {
                  0: 'All',
                  1: 'Government',
                  2: 'Private',
                }.entries)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(e.value),
                      selected: type == e.key,
                      onSelected: (_) => setState(() => type = e.key),
                    ),
                  ),
              ],
            ),
          ),
          SizedBox(
            height: 48,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                for (final d in [null, ...kDistricts])
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: ChoiceChip(
                      label: Text(d ?? 'All districts'),
                      selected: district == d,
                      onSelected: (_) => setState(() => district = d),
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '${list.length} of ${kHospitals.length} hospitals (major hospitals only)',
              ),
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: list.length,
              itemBuilder: (_, i) {
                final h = list[i];
                final label = hospitalLabel(h);
                final selected = label == sim.hospital;
                return TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: 1),
                  duration: Duration(milliseconds: 300 + min(i, 10) * 40),
                  builder: (_, v, child) => Opacity(
                    opacity: v,
                    child: Transform.translate(
                      offset: Offset(0, 20 * (1 - v)),
                      child: child,
                    ),
                  ),
                  child: Card(
                    shape: selected
                        ? RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                            side: BorderSide(
                              color: Theme.of(context).colorScheme.primary,
                              width: 2,
                            ),
                          )
                        : null,
                    child: ListTile(
                      leading: CircleAvatar(
                        child: Icon(
                          h.gov ? Icons.account_balance : Icons.local_hospital,
                        ),
                      ),
                      title: Text(h.name),
                      subtitle: Text(
                        '${h.place}, ${h.district} · ${h.gov ? 'Government' : 'Private'}',
                      ),
                      trailing: widget.canSelect
                          ? FilledButton.tonal(
                              onPressed: sim.sent
                                  ? null
                                  : () => widget.onSelect(label),
                              child: Text(selected ? 'Selected' : 'Select'),
                            )
                          : null,
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      );
    },
  );
}

// ================= Driver registration =================

class RegisterPage extends StatefulWidget {
  const RegisterPage({super.key});
  @override
  State<RegisterPage> createState() => _RegisterState();
}

class _RegisterState extends State<RegisterPage> {
  final name = TextEditingController(),
      phone = TextEditingController(),
      vehicle = TextEditingController(),
      pw = TextEditingController(),
      pw2 = TextEditingController();
  bool hide = true, loading = false, done = false;
  String? error;

  @override
  void dispose() {
    for (final c in [name, phone, vehicle, pw, pw2]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (name.text.trim().length < 2 ||
        phone.text.trim().isEmpty ||
        vehicle.text.trim().isEmpty) {
      setState(() => error = 'Fill in all the fields.');
      return;
    }
    if (pw.text.length < 8) {
      setState(() => error = 'Password must be at least 8 characters.');
      return;
    }
    if (pw.text != pw2.text) {
      setState(() => error = 'The two passwords do not match.');
      return;
    }
    setState(() {
      error = null;
      loading = true;
    });
    final err = await sim.register(
      name.text.trim(),
      phone.text.trim(),
      vehicle.text.trim(),
      pw.text,
    );
    if (!mounted) return;
    setState(() {
      loading = false;
      error = err;
      done = err == null;
    });
  }

  Widget _field(
    TextEditingController c,
    String label, {
    String? hint,
    TextInputType? type,
    bool secret = false,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: TextField(
      controller: c,
      keyboardType: type,
      obscureText: secret && hide,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        border: const OutlineInputBorder(),
        suffixIcon: secret
            ? IconButton(
                icon: Icon(hide ? Icons.visibility : Icons.visibility_off),
                onPressed: () => setState(() => hide = !hide),
              )
            : null,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Driver registration')),
    body: SafeArea(
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: done
                ? Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.hourglass_top,
                        size: 64,
                        color: Color(0xFFB45309),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'Registered. Waiting for admin approval.',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        'The admin will check your details, may call you, and then approve your account. You can sign in after that.',
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 20),
                      FilledButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('Back to sign in'),
                      ),
                    ],
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _field(name, 'Driver name'),
                      _field(phone, 'Phone number', type: TextInputType.phone),
                      _field(vehicle, 'Vehicle number', hint: 'KL-01-AB-1234'),
                      _field(pw, 'Password', secret: true),
                      _field(pw2, 'Confirm password', secret: true),
                      if (error != null)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Text(
                            error!,
                            style: const TextStyle(color: Colors.red),
                          ),
                        ),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          onPressed: loading ? null : _submit,
                          child: loading
                              ? const SizedBox(
                                  height: 18,
                                  width: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : const Text('Register'),
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    ),
  );
}

// ================= Live map =================

class LiveMapCard extends StatefulWidget {
  const LiveMapCard({super.key});
  @override
  State<LiveMapCard> createState() => _LiveMapState();
}

class _LiveMapState extends State<LiveMapCard> {
  final _ctl = MapController();

  void _fit(LatLng a, LatLng h) => _ctl.fitCamera(
    CameraFit.coordinates(
      coordinates: [a, h],
      padding: const EdgeInsets.all(48),
      maxZoom: 16,
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: sim,
    builder: (_, __) {
      if (sim.aLat == null || sim.hLat == null) {
        return Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              sim.sent
                  ? 'Waiting for the ambulance location...'
                  : 'The live map appears after the alert is sent.',
            ),
          ),
        );
      }
      final a = LatLng(sim.aLat!, sim.aLng!);
      final h = LatLng(sim.hLat!, sim.hLng!);
      final km = sim.distanceKm;
      return Card(
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            ListTile(
              leading: const Icon(Icons.route),
              title: Text(
                km == null
                    ? 'Live location'
                    : '${km.toStringAsFixed(1)} km away · ETA ${mmss(sim.eta)}',
              ),
              subtitle: Text(
                sim.hExact
                    ? 'Straight-line distance, rough ETA'
                    : 'Hospital position is not verified yet (approximate)',
              ),
              trailing: IconButton(
                tooltip: 'Show ambulance and hospital',
                icon: const Icon(Icons.center_focus_strong),
                onPressed: () => _fit(a, h),
              ),
            ),
            SizedBox(
              height: 260,
              child: FlutterMap(
                mapController: _ctl,
                options: MapOptions(
                  initialCameraFit: CameraFit.coordinates(
                    coordinates: [a, h],
                    padding: const EdgeInsets.all(48),
                    maxZoom: 16,
                  ),
                ),
                children: [
                  TileLayer(
                    urlTemplate:
                        'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                    userAgentPackageName: 'com.vikasthra.pranalink',
                  ),
                  if (sim.track.length > 1)
                    PolylineLayer(
                      polylines: [
                        Polyline(
                          points: sim.track,
                          strokeWidth: 4,
                          color: const Color(0xFF0F766E),
                        ),
                      ],
                    ),
                  MarkerLayer(
                    markers: [
                      Marker(
                        point: h,
                        width: 44,
                        height: 44,
                        child: const Icon(
                          Icons.local_hospital,
                          color: Colors.red,
                          size: 36,
                        ),
                      ),
                      Marker(
                        point: a,
                        width: 44,
                        height: 44,
                        child: const Icon(
                          Icons.emergency,
                          color: Color(0xFF0F766E),
                          size: 36,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const Padding(
              padding: EdgeInsets.all(6),
              child: Text(
                'Map data © OpenStreetMap contributors',
                style: TextStyle(fontSize: 11),
              ),
            ),
          ],
        ),
      );
    },
  );
}

// ================= Admin panel (inside the app) =================

class AdminHome extends StatefulWidget {
  const AdminHome({super.key});
  @override
  State<AdminHome> createState() => _AdminHomeState();
}

class _AdminHomeState extends State<AdminHome> {
  int tab = 0;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('PranaLink Admin'),
      actions: [
        IconButton(
          tooltip: 'Sign out',
          icon: const Icon(Icons.logout),
          onPressed: () {
            sim.logout();
            Navigator.of(context).pushReplacement(fadeRoute(const LoginPage()));
          },
        ),
      ],
    ),
    body: tab == 0 ? const AdminDrivers() : const AdminLocations(),
    bottomNavigationBar: NavigationBar(
      selectedIndex: tab,
      onDestinationSelected: (i) => setState(() => tab = i),
      destinations: const [
        NavigationDestination(
          icon: Icon(Icons.badge_outlined),
          label: 'Drivers',
        ),
        NavigationDestination(
          icon: Icon(Icons.place_outlined),
          label: 'Hospital locations',
        ),
      ],
    ),
  );
}

Color _adminStatusColor(String s) => switch (s) {
  'approved' => const Color(0xFF15803D),
  'pending' => const Color(0xFFB45309),
  _ => const Color(0xFFB91C1C),
};

class AdminDrivers extends StatefulWidget {
  const AdminDrivers({super.key});
  @override
  State<AdminDrivers> createState() => _AdminDriversState();
}

class _AdminDriversState extends State<AdminDrivers> {
  String filter = 'pending'; // '' = all
  List<dynamic> list = [];
  String? error;
  bool loading = true;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load();
    _timer = Timer.periodic(const Duration(seconds: 10), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final r = await sim.adminCall(
        'GET',
        '/admin/drivers${filter.isEmpty ? '' : '?status=$filter'}',
      );
      if (!mounted) return;
      setState(() {
        list = r as List;
        error = null;
        loading = false;
      });
    } on ApiError catch (e) {
      if (mounted) {
        setState(() {
          error = e.message;
          loading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          error = 'Cannot reach the server';
          loading = false;
        });
      }
    }
  }

  Future<void> _act(int id, String action) async {
    try {
      await sim.adminCall('POST', '/admin/drivers/$id/$action');
      await _load();
    } on ApiError catch (e) {
      if (mounted) setState(() => error = e.message);
    } catch (_) {
      if (mounted) setState(() => error = 'Cannot reach the server');
    }
  }

  String _when(dynamic ts) {
    final d = DateTime.fromMillisecondsSinceEpoch(((ts as num) * 1000).round());
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(d.day)}/${two(d.month)} ${two(d.hour)}:${two(d.minute)}';
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      SizedBox(
        height: 56,
        child: ListView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.all(10),
          children: [
            for (final f in const {
              'pending': 'Pending',
              'approved': 'Approved',
              'rejected': 'Rejected',
              'blocked': 'Blocked',
              '': 'All',
            }.entries)
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: ChoiceChip(
                  label: Text(f.value),
                  selected: filter == f.key,
                  onSelected: (_) {
                    setState(() {
                      filter = f.key;
                      loading = true;
                    });
                    _load();
                  },
                ),
              ),
          ],
        ),
      ),
      if (error != null)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(error!, style: const TextStyle(color: Colors.red)),
        ),
      Expanded(
        child: loading
            ? const Center(child: CircularProgressIndicator())
            : list.isEmpty
            ? const Center(child: Text('No drivers here.'))
            : ListView.builder(
                padding: const EdgeInsets.all(12),
                itemCount: list.length,
                itemBuilder: (_, i) {
                  final d = list[i] as Map<String, dynamic>;
                  final st = '${d['status']}';
                  final id = d['id'] as int;
                  return Card(
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                '${d['vehicle_no']}',
                                style: const TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 16,
                                ),
                              ),
                              Text(
                                st.toUpperCase(),
                                style: TextStyle(
                                  color: _adminStatusColor(st),
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                          Text('${d['driver_name']}  ·  ${d['phone']}'),
                          Text(
                            'Registered ${_when(d['created'])}',
                            style: const TextStyle(fontSize: 12),
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            children: [
                              if (st != 'approved')
                                FilledButton(
                                  onPressed: () => _act(id, 'approve'),
                                  child: const Text('Approve'),
                                ),
                              if (st == 'pending')
                                OutlinedButton(
                                  onPressed: () => _act(id, 'reject'),
                                  child: const Text('Reject'),
                                ),
                              if (st == 'approved')
                                OutlinedButton(
                                  onPressed: () => _act(id, 'block'),
                                  child: const Text('Block'),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
      ),
    ],
  );
}

class AdminLocations extends StatefulWidget {
  const AdminLocations({super.key});
  @override
  State<AdminLocations> createState() => _AdminLocationsState();
}

class _AdminLocationsState extends State<AdminLocations> {
  String filter = 'unverified'; // unverified | missing | verified | all
  List<dynamic> all = [];
  String? error;
  bool loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final r = await sim.adminCall('GET', '/admin/hospital-locations');
      if (!mounted) return;
      setState(() {
        all = r as List;
        error = null;
        loading = false;
      });
    } on ApiError catch (e) {
      if (mounted) {
        setState(() {
          error = e.message;
          loading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          error = 'Cannot reach the server';
          loading = false;
        });
      }
    }
  }

  LatLng? _parse(String s) {
    final m = RegExp(r'(-?\d+(?:\.\d+)?)\s*[, ]\s*(-?\d+(?:\.\d+)?)')
        .firstMatch(s);
    if (m == null) return null;
    return LatLng(double.parse(m.group(1)!), double.parse(m.group(2)!));
  }

  Future<void> _edit(Map<String, dynamic> h) async {
    final c = TextEditingController(
      text: h['lat'] == null
          ? ''
          : '${(h['lat'] as num).toStringAsFixed(5)}, ${(h['lng'] as num).toStringAsFixed(5)}',
    );
    final saved = await showDialog<LatLng>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setD) {
          final p = _parse(c.text);
          return AlertDialog(
            title: Text('${h['label']}', style: const TextStyle(fontSize: 16)),
            content: SizedBox(
              width: 360,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: c,
                    decoration: const InputDecoration(
                      labelText: 'Latitude, longitude',
                      hintText: '8.5241, 76.9366',
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (_) => setD(() {}),
                  ),
                  const SizedBox(height: 8),
                  if (p != null)
                    SizedBox(
                      height: 200,
                      child: FlutterMap(
                        key: ValueKey('${p.latitude},${p.longitude}'),
                        options: MapOptions(initialCenter: p, initialZoom: 16),
                        children: [
                          TileLayer(
                            urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                            userAgentPackageName: 'com.vikasthra.pranalink',
                          ),
                          MarkerLayer(
                            markers: [
                              Marker(
                                point: p,
                                width: 40,
                                height: 40,
                                child: const Icon(
                                  Icons.local_hospital,
                                  color: Colors.red,
                                  size: 32,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    )
                  else
                    const Text(
                      'Paste coordinates from Google Maps (right-click the hospital, click the numbers).',
                      style: TextStyle(fontSize: 12),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: p == null ? null : () => Navigator.pop(ctx, p),
                child: const Text('Save as verified'),
              ),
            ],
          );
        },
      ),
    );
    if (saved == null) return;
    try {
      await sim.adminCall('POST', '/admin/hospital-locations', {
        'label': h['label'],
        'lat': saved.latitude,
        'lng': saved.longitude,
      });
      await _load();
    } on ApiError catch (e) {
      if (mounted) setState(() => error = e.message);
    } catch (_) {
      if (mounted) setState(() => error = 'Cannot reach the server');
    }
  }

  @override
  Widget build(BuildContext context) {
    final list = all.where((h) {
      final m = h as Map<String, dynamic>;
      return switch (filter) {
        'missing' => m['lat'] == null,
        'verified' => m['verified'] == true,
        'unverified' => m['verified'] != true,
        _ => true,
      };
    }).toList();
    return Column(
      children: [
        SizedBox(
          height: 56,
          child: ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(10),
            children: [
              for (final f in const {
                'unverified': 'Not verified',
                'missing': 'Missing',
                'verified': 'Verified',
                'all': 'All',
              }.entries)
                Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(f.value),
                    selected: filter == f.key,
                    onSelected: (_) => setState(() => filter = f.key),
                  ),
                ),
            ],
          ),
        ),
        if (error != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(error!, style: const TextStyle(color: Colors.red)),
          ),
        Expanded(
          child: loading
              ? const Center(child: CircularProgressIndicator())
              : list.isEmpty
              ? const Center(child: Text('Nothing here.'))
              : ListView.builder(
                  padding: const EdgeInsets.all(12),
                  itemCount: list.length,
                  itemBuilder: (_, i) {
                    final h = list[i] as Map<String, dynamic>;
                    final ok = h['verified'] == true;
                    final has = h['lat'] != null;
                    return Card(
                      child: ListTile(
                        title: Text('${h['label']}'),
                        subtitle: Text(
                          '${h['district']}  ·  ${has ? '${(h['lat'] as num).toStringAsFixed(4)}, ${(h['lng'] as num).toStringAsFixed(4)}' : 'No location yet'}',
                        ),
                        leading: Icon(
                          ok ? Icons.check_circle : Icons.help_outline,
                          color: ok
                              ? const Color(0xFF15803D)
                              : const Color(0xFFB45309),
                        ),
                        trailing: IconButton(
                          tooltip: 'Edit location',
                          icon: const Icon(Icons.edit_location_alt_outlined),
                          onPressed: () => _edit(h),
                        ),
                        onTap: () => _edit(h),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
