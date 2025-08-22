import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:workmanager/workmanager.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:http/http.dart' as http;
import 'dart:async';
import 'dart:convert';

@pragma('vm:entry-point')
void callbackDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    if (task == 'location_task') {
      WidgetsFlutterBinding.ensureInitialized();
      try {
        // Initialize Firebase if not already initialized
        if (Firebase.apps.isEmpty) {
          await Firebase.initializeApp();
        }

        final prefs = await SharedPreferences.getInstance();
        final userId = prefs.getString('userId');
        final isTrackingEnabled = prefs.getBool('isTrackingEnabled') ?? false;

        if (userId == null) {
          debugPrint('Background task: No userId found at ${DateTime.now()}');
          return Future.value(true);
        }

        // Only proceed if tracking is enabled
        if (!isTrackingEnabled) {
          debugPrint(
            'Background task: Tracking is disabled at ${DateTime.now()}',
          );
          return Future.value(true);
        }

        // Check location permission
        LocationPermission permission = await Geolocator.checkPermission();
        if (permission != LocationPermission.always &&
            permission != LocationPermission.whileInUse) {
          debugPrint(
            'Background task: No location permission at ${DateTime.now()}',
          );
          await prefs.setBool('background_registered', false);
          return Future.value(true);
        }

        bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
        if (!serviceEnabled) {
          debugPrint(
            'Background task: Location services disabled at ${DateTime.now()}',
          );
          return Future.value(true);
        }

        // Get current location
        final position = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 30),
        );

        // Store location locally
        final locationData = {
          'latitude': position.latitude,
          'longitude': position.longitude,
          'timestamp': Timestamp.now().toDate().toIso8601String(),
          'source': 'background',
        };

        // Load existing locations from SharedPreferences
        List<dynamic> cachedLocations = [];
        String? cachedData = prefs.getString('cached_locations_$userId');
        if (cachedData != null) {
          cachedLocations = jsonDecode(cachedData);
        }

        // Add new location to cache
        cachedLocations.add(locationData);
        await prefs.setString(
          'cached_locations_$userId',
          jsonEncode(cachedLocations),
        );

        debugPrint(
          'Background location cached at ${DateTime.now()}: ${position.latitude}, ${position.longitude}',
        );

        // Check internet connectivity
        bool isOnline = await _checkInternetConnectivity();
        debugPrint('Internet check result at ${DateTime.now()}: $isOnline');

        if (isOnline && cachedLocations.isNotEmpty) {
          try {
            final batch = FirebaseFirestore.instance.batch();
            for (var loc in cachedLocations) {
              var docRef = FirebaseFirestore.instance
                  .collection('app_users')
                  .doc(userId)
                  .collection('locations')
                  .doc();
              batch.set(docRef, {
                'latitude': loc['latitude'],
                'longitude': loc['longitude'],
                'timestamp': Timestamp.fromDate(
                  DateTime.parse(loc['timestamp']),
                ),
                'source': loc['source'],
              });
            }
            await batch.commit();
            debugPrint(
              'Pushed ${cachedLocations.length} locations to Firestore at ${DateTime.now()}',
            );
            // Clear cache after successful upload
            await prefs.remove('cached_locations_$userId');
          } catch (e) {
            debugPrint('Error pushing cached locations to Firestore: $e');
            // Keep cached data if upload fails
          }
        } else {
          debugPrint(
            'No internet connection at ${DateTime.now()}, keeping ${cachedLocations.length} locations in cache',
          );
        }
      } catch (e) {
        debugPrint('Background location error at ${DateTime.now()}: $e');
      }
    }
    return Future.value(true);
  });
}

// Helper function to check actual internet connectivity with multiple endpoints
Future<bool> _checkInternetConnectivity() async {
  const endpoints = [
    'https://www.google.com',
    'https://1.1.1.1', // Cloudflare
    'https://www.cloudflare.com',
  ];

  for (var endpoint in endpoints) {
    try {
      final response = await http
          .get(Uri.parse(endpoint))
          .timeout(const Duration(seconds: 10));
      if (response.statusCode == 200) {
        debugPrint('Internet check succeeded for $endpoint');
        return true;
      }
    } catch (e) {
      debugPrint('Internet check failed for $endpoint: $e');
    }
  }
  debugPrint('All internet connectivity checks failed');
  return false;
}

void main() {
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  Future<void> _initializeFirebase() async {
    await Firebase.initializeApp();
    FirebaseFirestore.instance.settings = const Settings(
      persistenceEnabled: true,
    );
    await Workmanager().initialize(
      callbackDispatcher,
      isInDebugMode: false,
    ); // Set to false for testing
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Location Tracker',
      theme: ThemeData(
        useMaterial3: true,
        primarySwatch: Colors.blue,
        inputDecorationTheme: InputDecorationTheme(
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
          filled: true,
          fillColor: Colors.grey[100],
        ),
        elevatedButtonTheme: ElevatedButtonThemeData(
          style: ElevatedButton.styleFrom(
            padding: const EdgeInsets.symmetric(vertical: 16),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(8),
            ),
          ),
        ),
      ),
      home: FutureBuilder(
        future: _initializeFirebase(),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Scaffold(
              body: Center(child: CircularProgressIndicator()),
            );
          }
          if (snapshot.hasError) {
            return Scaffold(
              body: Center(
                child: Text('Initialization error: ${snapshot.error}'),
              ),
            );
          }
          return const AuthWrapper();
        },
      ),
    );
  }
}

class AuthWrapper extends StatefulWidget {
  const AuthWrapper({super.key});

  @override
  _AuthWrapperState createState() => _AuthWrapperState();
}

class _AuthWrapperState extends State<AuthWrapper> {
  String? _userId;
  String? _name;
  String? _mobile;
  bool _isLoading = true;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _checkAuthState();
  }

  Future<void> _checkAuthState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final userId = prefs.getString('userId');
      final name = prefs.getString('name');
      final mobile = prefs.getString('mobile');
      if (userId != null && name != null && mobile != null) {
        setState(() {
          _userId = userId;
          _name = name;
          _mobile = mobile;
          _isLoading = false;
        });
      } else {
        setState(() {
          _isLoading = false;
        });
      }
    } catch (e) {
      setState(() {
        _errorMessage = 'Error checking auth state: $e';
        _isLoading = false;
      });
    }
  }

  void _onLogin(String userId, String name, String mobile) {
    setState(() {
      _userId = userId;
      _name = name;
      _mobile = mobile;
      _errorMessage = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    if (_userId == null) {
      return LoginScreen(onLogin: _onLogin);
    }
    return HomeScreen(userId: _userId!, name: _name!, mobile: _mobile!);
  }
}

class LoginScreen extends StatefulWidget {
  final Function(String, String, String) onLogin;

  const LoginScreen({super.key, required this.onLogin});

  @override
  _LoginScreenState createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _mobileController = TextEditingController();
  final _passwordController = TextEditingController();
  String? _errorMessage;
  bool _isLoading = false;

  Future<void> _login() async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });
    try {
      final mobile = _mobileController.text.trim();
      final password = _passwordController.text;
      if (mobile.isEmpty || password.isEmpty) {
        throw Exception('Mobile and password are required');
      }
      final query = await FirebaseFirestore.instance
          .collection('app_users')
          .where('mobile', isEqualTo: mobile)
          .where('password', isEqualTo: password)
          .where('role', isEqualTo: 'user')
          .limit(1)
          .get();
      if (query.docs.isEmpty) {
        throw Exception('Invalid mobile or password');
      }
      final userDoc = query.docs.first;
      final userId = userDoc.id;
      final name = userDoc['name'] as String;
      final mobileValue = userDoc['mobile'] as String;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('userId', userId);
      await prefs.setString('name', name);
      await prefs.setString('mobile', mobileValue);
      widget.onLogin(userId, name, mobileValue);
    } catch (e) {
      setState(() {
        _errorMessage = 'Error: $e';
      });
    } finally {
      setState(() {
        _isLoading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('User Login'), centerTitle: true),
      body: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(
              'Location Tracker',
              style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.bold,
                color: Theme.of(context).primaryColor,
              ),
            ),
            const SizedBox(height: 32),
            TextField(
              controller: _mobileController,
              decoration: const InputDecoration(
                labelText: 'Mobile Number',
                hintText: 'Enter your mobile number',
              ),
              keyboardType: TextInputType.phone,
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _passwordController,
              decoration: const InputDecoration(
                labelText: 'Password',
                hintText: 'Enter your password',
              ),
              obscureText: true,
            ),
            const SizedBox(height: 24),
            _isLoading
                ? const CircularProgressIndicator()
                : ElevatedButton(
                    onPressed: _login,
                    child: const Text('Login', style: TextStyle(fontSize: 16)),
                    style: ElevatedButton.styleFrom(
                      minimumSize: const Size(double.infinity, 50),
                    ),
                  ),
            if (_errorMessage != null) ...[
              const SizedBox(height: 16),
              Text(
                _errorMessage!,
                style: const TextStyle(color: Colors.red),
                textAlign: TextAlign.center,
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  void dispose() {
    _mobileController.dispose();
    _passwordController.dispose();
    super.dispose();
  }
}

class HomeScreen extends StatefulWidget {
  final String userId;
  final String name;
  final String mobile;

  const HomeScreen({
    super.key,
    required this.userId,
    required this.name,
    required this.mobile,
  });

  @override
  _HomeScreenState createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  bool _detailsSubmitted = false;
  String _permissionStatus = 'Unknown';
  String _locationServiceStatus = 'Unknown';
  String _connectivityStatus = 'Unknown';
  Timer? _permissionTimer;
  bool _isTrackingEnabled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadUserDetails();
    _startPermissionMonitoring();
    _loadTrackingState();
    _pushCachedLocations(); // Push any cached locations when app opens
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _permissionTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadTrackingState() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _isTrackingEnabled = prefs.getBool('isTrackingEnabled') ?? false;
    });
    if (_isTrackingEnabled) {
      await _checkAndHandlePermissions();
    }
  }

  Future<void> _toggleTracking(bool enable) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('isTrackingEnabled', enable);
    setState(() {
      _isTrackingEnabled = enable;
    });

    if (enable) {
      await _checkAndHandlePermissions();
      if (_permissionStatus == 'Always') {
        await _registerBackgroundTask();
      }
    } else {
      await _cancelBackgroundTask();
    }

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          enable ? 'Location tracking enabled' : 'Location tracking disabled',
        ),
        backgroundColor: enable ? Colors.green : Colors.orange,
      ),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed && _isTrackingEnabled) {
      _checkAndHandlePermissions();
      _pushCachedLocations(); // Push cached locations when app resumes
    }
  }

  void _startPermissionMonitoring() {
    _permissionTimer = Timer.periodic(const Duration(seconds: 5), (timer) {
      if (_isTrackingEnabled) {
        _checkAndHandlePermissions();
      }
      _updateConnectivityStatus();
    });
    if (_isTrackingEnabled) {
      _checkAndHandlePermissions();
    }
    _updateConnectivityStatus();
  }

  Future<void> _updateConnectivityStatus() async {
    try {
      bool isOnline = await _checkInternetConnectivity();
      setState(() {
        _connectivityStatus = isOnline ? 'Online' : 'Offline';
      });
    } catch (e) {
      debugPrint('Error checking connectivity: $e');
      setState(() {
        _connectivityStatus = 'Unknown';
      });
    }
  }

  Future<void> _checkAndHandlePermissions() async {
    if (!_isTrackingEnabled) {
      setState(() {
        _permissionStatus = 'Disabled';
        _locationServiceStatus = 'Disabled';
      });
      return;
    }

    try {
      LocationPermission permission = await Geolocator.checkPermission();
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();

      setState(() {
        _permissionStatus = _getPermissionStatusText(permission);
        _locationServiceStatus = serviceEnabled ? 'Enabled' : 'Disabled';
      });

      if (permission == LocationPermission.always) {
        await _registerBackgroundTask();
      } else if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        await _cancelBackgroundTask();
      }
    } catch (e) {
      debugPrint('Error checking permissions at ${DateTime.now()}: $e');
    }
  }

  String _getPermissionStatusText(LocationPermission permission) {
    switch (permission) {
      case LocationPermission.denied:
        return 'Denied';
      case LocationPermission.deniedForever:
        return 'Permanently Denied';
      case LocationPermission.whileInUse:
        return 'While in Use';
      case LocationPermission.always:
        return 'Always';
      default:
        return 'Unknown';
    }
  }

  Future<bool> _handleLocationPermission({
    bool requireBackground = false,
  }) async {
    if (!_isTrackingEnabled) {
      return false;
    }

    bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      _showLocationServiceDialog();
      return false;
    }
    LocationPermission permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
      if (permission == LocationPermission.denied) {
        _showPermissionDialog();
        return false;
      }
    }

    if (permission == LocationPermission.deniedForever) {
      _showPermanentlyDeniedDialog();
      return false;
    }
    if (requireBackground && permission != LocationPermission.always) {
      _showBackgroundPermissionDialog();
      return false;
    }
    return permission == LocationPermission.whileInUse ||
        permission == LocationPermission.always;
  }

  void _showLocationServiceDialog() {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          title: const Text('Location Services Disabled'),
          content: const Text(
            'Please enable location services in your device settings to use this feature.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
                Geolocator.openLocationSettings();
              },
              child: const Text('Open Settings'),
            ),
          ],
        );
      },
    );
  }

  void _showPermissionDialog() {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          title: const Text('Location Permission Required'),
          content: const Text(
            'This app needs location permission to track your location. Please grant permission when prompted.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
                Geolocator.requestPermission();
              },
              child: const Text('Grant Permission'),
            ),
          ],
        );
      },
    );
  }

  void _showPermanentlyDeniedDialog() {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          title: const Text('Location Permission Required'),
          content: const Text(
            'Location permission has been permanently denied. Please enable it in app settings to use location features.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
                Geolocator.openAppSettings();
              },
              child: const Text('Open Settings'),
            ),
          ],
        );
      },
    );
  }

  void _showBackgroundPermissionDialog() {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          title: const Text('Background Location Required'),
          content: const Text(
            'For continuous location tracking, please grant "Always" location permission in your device settings.\n\nSteps:\n1. Go to App Settings\n2. Find Location Permission\n3. Select "Allow all the time"',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Later'),
            ),
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
                Geolocator.openAppSettings();
              },
              child: const Text('Open Settings'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _requestBatteryOptimizationExemption() async {
    if (await Permission.ignoreBatteryOptimizations.isDenied) {
      await Permission.ignoreBatteryOptimizations.request();
    }
  }

  Future<void> _registerBackgroundTask() async {
    if (!_isTrackingEnabled) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      bool isRegistered = prefs.getBool('background_registered') ?? false;

      if (!isRegistered) {
        await _requestBatteryOptimizationExemption();
        await Workmanager().registerPeriodicTask(
          'location_task',
          'location_task',
          frequency: const Duration(minutes: 5),
          initialDelay: const Duration(seconds: 10),
          constraints: Constraints(
            networkType: NetworkType.notRequired,
            requiresBatteryNotLow: false,
            requiresCharging: false,
          ),
          existingWorkPolicy: ExistingPeriodicWorkPolicy.replace,
        );
        await prefs.setBool('background_registered', true);
        debugPrint(
          'Background location task registered successfully at ${DateTime.now()}',
        );
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Background location tracking enabled! Location will be cached every 15 minutes.',
              ),
              backgroundColor: Colors.green,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('Error registering background task at ${DateTime.now()}: $e');
    }
  }

  Future<void> _cancelBackgroundTask() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      bool isRegistered = prefs.getBool('background_registered') ?? false;

      if (isRegistered) {
        await Workmanager().cancelByUniqueName('location_task');
        await prefs.setBool('background_registered', false);
        debugPrint('Background location task cancelled at ${DateTime.now()}');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Background location tracking disabled'),
              backgroundColor: Colors.orange,
            ),
          );
        }
      }
    } catch (e) {
      debugPrint('Error cancelling background task at ${DateTime.now()}: $e');
    }
  }

  Future<void> _loadUserDetails() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.containsKey('userId')) {
      setState(() {
        _detailsSubmitted = true;
      });
      if (_isTrackingEnabled) {
        LocationPermission permission = await Geolocator.checkPermission();
        if (permission == LocationPermission.always) {
          await _registerBackgroundTask();
        }
      }
    }
  }

  Future<void> _saveUserDetails(String name, String mobile) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('name', name);
    await prefs.setString('mobile', mobile);
    setState(() {
      _detailsSubmitted = true;
    });
  }

  Future<void> _pushLocation() async {
    if (!_isTrackingEnabled) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Location tracking is disabled. Enable tracking first.',
          ),
          backgroundColor: Colors.orange,
        ),
      );
      return;
    }

    if (!await _handleLocationPermission()) {
      return;
    }
    try {
      Position position = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
        timeLimit: const Duration(seconds: 30),
      );

      bool isOnline = await _checkInternetConnectivity();
      debugPrint('Manual push internet check at ${DateTime.now()}: $isOnline');

      if (isOnline) {
        await FirebaseFirestore.instance
            .collection('app_users')
            .doc(widget.userId)
            .collection('locations')
            .add({
              'latitude': position.latitude,
              'longitude': position.longitude,
              'timestamp': Timestamp.now(),
              'source': 'manual',
            });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Location pushed: ${position.latitude.toStringAsFixed(6)}, ${position.longitude.toStringAsFixed(6)}',
            ),
            backgroundColor: Colors.green,
          ),
        );
      } else {
        // Store manually pushed location in cache if offline
        final locationData = {
          'latitude': position.latitude,
          'longitude': position.longitude,
          'timestamp': Timestamp.now().toDate().toIso8601String(),
          'source': 'manual',
        };
        final prefs = await SharedPreferences.getInstance();
        List<dynamic> cachedLocations = [];
        String? cachedData = prefs.getString(
          'cached_locations_${widget.userId}',
        );
        if (cachedData != null) {
          cachedLocations = jsonDecode(cachedData);
        }
        cachedLocations.add(locationData);
        await prefs.setString(
          'cached_locations_${widget.userId}',
          jsonEncode(cachedLocations),
        );
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No internet connection. Location cached locally.'),
            backgroundColor: Colors.orange,
          ),
        );
      }
    } catch (e) {
      debugPrint('Error pushing manual location at ${DateTime.now()}: $e');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Error pushing location: $e'),
          backgroundColor: Colors.red,
        ),
      );
    }
  }

  Future<void> _pushCachedLocations() async {
    try {
      bool isOnline = await _checkInternetConnectivity();
      debugPrint(
        'Cached locations push internet check at ${DateTime.now()}: $isOnline',
      );
      if (!isOnline) {
        debugPrint(
          'No internet connection, skipping cached location push at ${DateTime.now()}',
        );
        return;
      }

      final prefs = await SharedPreferences.getInstance();
      String? cachedData = prefs.getString('cached_locations_${widget.userId}');
      if (cachedData != null) {
        List<dynamic> cachedLocations = jsonDecode(cachedData);
        if (cachedLocations.isNotEmpty) {
          final batch = FirebaseFirestore.instance.batch();
          for (var loc in cachedLocations) {
            var docRef = FirebaseFirestore.instance
                .collection('app_users')
                .doc(widget.userId)
                .collection('locations')
                .doc();
            batch.set(docRef, {
              'latitude': loc['latitude'],
              'longitude': loc['longitude'],
              'timestamp': Timestamp.fromDate(DateTime.parse(loc['timestamp'])),
              'source': loc['source'],
            });
          }
          await batch.commit();
          debugPrint(
            'Pushed ${cachedLocations.length} cached locations to Firestore at ${DateTime.now()}',
          );
          await prefs.remove('cached_locations_${widget.userId}');
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  'Pushed ${cachedLocations.length} cached locations to server',
                ),
                backgroundColor: Colors.green,
              ),
            );
          }
        }
      }
    } catch (e) {
      debugPrint('Error pushing cached locations at ${DateTime.now()}: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error pushing cached locations: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    }
  }

  Future<void> _requestBackgroundPermission() async {
    if (!_isTrackingEnabled) {
      await _toggleTracking(true);
      return;
    }

    LocationPermission permission = await Geolocator.checkPermission();
    if (permission != LocationPermission.always) {
      _showBackgroundPermissionDialog();
    } else {
      await _registerBackgroundTask();
    }
  }

  void _showEditDialog() {
    final nameController = TextEditingController(text: widget.name);
    final mobileController = TextEditingController(text: widget.mobile);
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Edit Details'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: 'Name',
                  hintText: 'Enter your name',
                ),
              ),
              TextField(
                controller: mobileController,
                decoration: const InputDecoration(
                  labelText: 'Mobile Number',
                  hintText: 'Enter your mobile number',
                ),
                keyboardType: TextInputType.phone,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () async {
                if (nameController.text.isNotEmpty &&
                    mobileController.text.isNotEmpty) {
                  await _saveUserDetails(
                    nameController.text,
                    mobileController.text,
                  );
                  await FirebaseFirestore.instance
                      .collection('app_users')
                      .doc(widget.userId)
                      .update({
                        'name': nameController.text,
                        'mobile': mobileController.text,
                        'updatedAt': Timestamp.now(),
                      });
                  if (mounted) {
                    Navigator.pop(context);
                  }
                }
              },
              child: const Text('Save'),
            ),
          ],
        );
      },
    );
  }

  void _showLocationHistory() {
    // Implementation for viewing location history (unchanged)
  }

  void _testBackgroundTask() {
    // Implementation for testing background task (unchanged)
  }

  void _showBatteryOptimizationDialog() {
    showDialog(
      context: context,
      builder: (BuildContext context) {
        return AlertDialog(
          title: const Text('Battery Optimization'),
          content: const Text(
            'To ensure location updates every 15 minutes, please disable battery optimization for this app.\n\nSteps:\n1. Go to Settings > Apps > Location Tracker\n2. Select Battery > Allow background usage\n3. Disable Battery Optimization',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () {
                Navigator.of(context).pop();
                Permission.ignoreBatteryOptimizations.request();
              },
              child: const Text('Open Settings'),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_detailsSubmitted) {
      final nameController = TextEditingController();
      final mobileController = TextEditingController();
      return Scaffold(
        appBar: AppBar(title: const Text('Enter Details')),
        body: Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              TextField(
                controller: nameController,
                decoration: const InputDecoration(
                  labelText: 'Name',
                  hintText: 'Enter your name',
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: mobileController,
                decoration: const InputDecoration(
                  labelText: 'Mobile Number',
                  hintText: 'Enter your mobile number',
                ),
                keyboardType: TextInputType.phone,
              ),
              const SizedBox(height: 24),
              ElevatedButton(
                onPressed: () async {
                  if (nameController.text.isNotEmpty &&
                      mobileController.text.isNotEmpty) {
                    await _saveUserDetails(
                      nameController.text,
                      mobileController.text,
                    );
                    await FirebaseFirestore.instance
                        .collection('app_users')
                        .doc(widget.userId)
                        .update({
                          'name': nameController.text,
                          'mobile': mobileController.text,
                          'updatedAt': Timestamp.now(),
                        });
                  }
                },
                child: const Text('Submit', style: TextStyle(fontSize: 16)),
                style: ElevatedButton.styleFrom(
                  minimumSize: const Size(double.infinity, 50),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: Text('Welcome, ${widget.name}'),
        centerTitle: true,
        actions: [
          IconButton(
            icon: const Icon(Icons.person),
            onPressed: _showEditDialog,
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Location Status',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Tracking:'),
                        Switch(
                          value: _isTrackingEnabled,
                          onChanged: (value) => _toggleTracking(value),
                          activeColor: Colors.green,
                          inactiveThumbColor: Colors.red,
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Permission:'),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: _getPermissionColor(),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            _isTrackingEnabled ? _permissionStatus : 'Disabled',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Location Service:'),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color:
                                _locationServiceStatus == 'Enabled' &&
                                    _isTrackingEnabled
                                ? Colors.green
                                : Colors.red,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            _isTrackingEnabled
                                ? _locationServiceStatus
                                : 'Disabled',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('Connectivity:'),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: _connectivityStatus == 'Online'
                                ? Colors.green
                                : Colors.red,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            _connectivityStatus,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 24),
            ElevatedButton(
              onPressed: _isTrackingEnabled ? _pushLocation : null,
              child: const Text(
                'Push Location Now',
                style: TextStyle(fontSize: 16),
              ),
              style: ElevatedButton.styleFrom(
                minimumSize: const Size(double.infinity, 50),
                backgroundColor: _isTrackingEnabled ? Colors.blue : Colors.grey,
              ),
            ),
            const SizedBox(height: 16),
            ElevatedButton(
              onPressed: _requestBackgroundPermission,
              child: const Text(
                'Enable Background Tracking',
                style: TextStyle(fontSize: 16),
              ),
              style: ElevatedButton.styleFrom(
                minimumSize: const Size(double.infinity, 50),
                backgroundColor: Colors.green,
              ),
            ),
            const SizedBox(height: 12),
            ElevatedButton(
              onPressed: _showBatteryOptimizationDialog,
              child: const Text(
                'Battery Settings Help',
                style: TextStyle(fontSize: 14),
              ),
              style: ElevatedButton.styleFrom(
                minimumSize: const Size(double.infinity, 40),
                backgroundColor: Colors.grey[600],
              ),
            ),
            const SizedBox(height: 24),
            Card(
              color: Colors.blue[50],
              child: Padding(
                padding: const EdgeInsets.all(16.0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Background Tracking Info:',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 8),
                    const Text(
                      '• Toggle tracking to enable/disable location updates',
                    ),
                    const Text(
                      '• Grant "Always" permission for background tracking',
                    ),
                    const Text(
                      '• Location is cached every 15 minutes when tracking is on',
                    ),
                    const Text(
                      '• Cached locations are uploaded when internet is available',
                    ),
                    if (_permissionStatus == 'Always' &&
                        _isTrackingEnabled) ...[
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Colors.green[100],
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Row(
                          children: [
                            Icon(
                              Icons.check_circle,
                              color: Colors.green,
                              size: 20,
                            ),
                            SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Background tracking is active!',
                                style: TextStyle(
                                  color: Colors.green,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Color _getPermissionColor() {
    if (!_isTrackingEnabled) {
      return Colors.grey;
    }
    switch (_permissionStatus) {
      case 'Always':
        return Colors.green;
      case 'While in Use':
        return Colors.orange;
      case 'Denied':
      case 'Permanently Denied':
        return Colors.red;
      default:
        return Colors.grey;
    }
  }
}
