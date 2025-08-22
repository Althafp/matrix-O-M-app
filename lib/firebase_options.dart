import 'package:firebase_core/firebase_core.dart' show FirebaseOptions;
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;

class DefaultFirebaseOptions {
  static FirebaseOptions get currentPlatform {
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        return android;
      // Add other platforms if needed
      default:
        throw UnsupportedError(
          'Default Firebase options are not supported for this platform.',
        );
    }
  }

  static const FirebaseOptions android = FirebaseOptions(
    apiKey: "AIzaSyBJK6CSZhsC_H2j-346oWRgKR-z8512-u0",
    authDomain: "last-drop.firebaseapp.com",
    databaseURL: "https://last-drop-default-rtdb.firebaseio.com",
    projectId: "last-drop",
    storageBucket: "last-drop.firebasestorage.app",
    messagingSenderId: "981968218711",
    appId: "1:981968218711:web:fb6efe5c8baf66ddadd112",
    measurementId: "G-8R8F41TZVC",
  );
}
