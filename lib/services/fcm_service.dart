import 'dart:async';
import 'dart:io' show Platform;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Firebase Cloud Messaging service: owns permissions, token lifecycle,
/// Firestore persistence, and foreground message handling.
///
/// Tokens are stored as documents in `users/{uid}/fcmTokens/{token}`,
/// using the token string itself as the document id. This makes
/// re-registration idempotent and token rotation atomic.
class FcmService {
  FcmService({
    FirebaseMessaging? messaging,
    FirebaseFirestore? firestore,
    FirebaseAuth? auth,
  }) : _messaging = messaging ?? FirebaseMessaging.instance,
       _firestore = firestore ?? FirebaseFirestore.instance,
       _auth = auth ?? FirebaseAuth.instance;

  /// Shared instance used across the app (main.dart's initialize() call,
  /// and any UI code that wants to force a token refresh, e.g. after
  /// sign-in).
  static final FcmService instance = FcmService();

  final FirebaseMessaging _messaging;
  final FirebaseFirestore _firestore;
  final FirebaseAuth _auth;

  static const String _usersCollection = 'users';
  static const String _tokensSubcollection = 'fcmTokens';

  /// Set to true once [initialize] has run, so duplicate calls from the
  /// framework (e.g., hot restart) don't double-register listeners.
  bool _initialized = false;

  /// Most recently persisted token for the current uid, so logout can
  /// remove exactly the doc this device wrote.
  String? _currentToken;

  /// Listener on the auth stream that registers/unregisters the token
  /// when the signed-in user changes. Kept here so [dispose] can cancel
  /// it cleanly.
  StreamSubscription<User?>? _authSub;

  /// Token refresh subscription. Also cancelled in [dispose].
  StreamSubscription<String>? _tokenRefreshSub;

  // ============================================================
  // Initialization
  // ============================================================

  /// Request notification permission, fetch the current token, and wire
  /// up the refresh + foreground listeners. Safe to call more than once.
  Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    // Notification settings — must be awaited BEFORE getToken() on iOS,
    // otherwise the OS may silently return null. Provisional returns
    // granted=false but is enough for silent pushes; we still attempt
    // getToken in either case.
    try {
      final settings = await _messaging.requestPermission(
        alert: true,
        badge: true,
        sound: true,
        provisional: false,
      );
      debugPrint('FCM permission status: ${settings.authorizationStatus}');
    } on MissingPluginException catch (_) {
      // Running in a non-Flutter context (e.g., unit tests).
    } catch (e) {
      debugPrint('FCM requestPermission failed: $e');
    }

    // Foreground message listener — surfaces notifications as a
    // snackbar via the global scaffold messenger key.
    try {
      FirebaseMessaging.onMessage.listen(_onForegroundMessage);
    } catch (e) {
      debugPrint('FCM onMessage listen failed: $e');
    }

    // Token refresh — Firebase rotates tokens roughly monthly; when it
    // does, the old doc must be deleted and a new one written.
    _tokenRefreshSub = _messaging.onTokenRefresh.listen((newToken) async {
      final user = _auth.currentUser;
      if (user == null) {
        _currentToken = newToken;
        print("FCM TOKEN ${_currentToken}");
        return;
      }
      await _swapToken(user.uid, newToken);
    });

    // Wire auth state: register on login, unregister on logout.
    _authSub = _auth.authStateChanges().listen(_onAuthStateChanged);

    // If we already have a signed-in user when initialize() runs (e.g.,
    // when called after a hot restart that didn't change auth state),
    // make sure their token is registered.
    final existing = _auth.currentUser;
    if (existing != null) {
      // Fire and forget — UI should not block on token fetch.
      unawaited(registerTokenForUser(existing.uid));
    }
  }

  // ============================================================
  // Token registration / unregistration
  // ============================================================

  /// Persists the device's current FCM token for [uid]. Idempotent:
  /// re-running just bumps `lastSeenAt`. Returns the token written,
  /// or null if the platform refused to provide one.
  Future<String?> registerTokenForUser(String uid) async {
    if (uid.isEmpty) return null;

    String? token;
    try {
      token = await _messaging.getToken();
      print("FCM TOKEN ${token}");
    } catch (e) {
      debugPrint('FCM getToken failed: $e');
      return null;
    }
    if (token == null || token.isEmpty) {
      debugPrint('FCM getToken returned null/empty for uid=$uid');
      return null;
    }

    try {
      await _persistToken(
        uid: uid,
        token: token,
        // First time we see this token at this device, treat it as new.
        isNewToken: token != _currentToken,
      );
      _currentToken = token;
    } catch (e) {
      debugPrint('FCM persistToken failed: $e');
    }
    return token;
  }

  /// Removes the token registered for the *current* device on logout.
  /// Safe to call when no token is cached — becomes a no-op.
  Future<void> unregisterCurrentToken() async {
    final token = _currentToken;
    final user = _auth.currentUser;
    if (token == null || user == null) {
      _currentToken = null;
      return;
    }
    try {
      await _firestore
          .collection('$_usersCollection/${user.uid}/$_tokensSubcollection')
          .doc(token)
          .delete();
    } catch (e) {
      debugPrint('FCM unregister failed: $e');
    } finally {
      _currentToken = null;
    }
  }

  /// Cancels all listeners — call from main() during teardown or tests.
  void dispose() {
    _authSub?.cancel();
    _tokenRefreshSub?.cancel();
    _initialized = false;
  }

  // ============================================================
  // Firestore writes
  // ============================================================

  Future<void> _persistToken({
    required String uid,
    required String token,
    required bool isNewToken,
  }) async {
    final userRef = _firestore.collection(_usersCollection).doc(uid);
    final tokenRef = userRef.collection(_tokensSubcollection).doc(token);

    final now = DateTime.now();
    final platform = _detectPlatform();

    final user = _auth.currentUser;
    final batch = _firestore.batch();

    // Touch the parent user doc so it exists even if the token is the
    // first write for that uid. merge=true preserves any profile fields.
    batch.set(userRef, {
      'uid': uid,
      'email': user?.email,
      'displayName': user?.displayName ?? user?.email,
      'lastActiveAt': Timestamp.fromDate(now),
      'platform': platform,
    }, SetOptions(merge: true));

    batch.set(tokenRef, {
      'platform': platform,
      'createdAt': isNewToken
          ? Timestamp.fromDate(now)
          : FieldValue.serverTimestamp(),
      'lastSeenAt': FieldValue.serverTimestamp(),
      'appVersion': _appVersionLabel,
    }, SetOptions(merge: true));

    await batch.commit();
  }

  Future<void> _swapToken(String uid, String newToken) async {
    final oldToken = _currentToken;
    _currentToken = newToken;

    final tokensRef = _firestore.collection(
      '$_usersCollection/$uid/$_tokensSubcollection',
    );
    try {
      if (oldToken != null && oldToken != newToken) {
        await tokensRef.doc(oldToken).delete();
      }
      await tokensRef.doc(newToken).set({
        'platform': _detectPlatform(),
        'createdAt': oldToken == newToken ? null : FieldValue.serverTimestamp(),
        'lastSeenAt': FieldValue.serverTimestamp(),
        'appVersion': _appVersionLabel,
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint('FCM swapToken failed: $e');
    }
  }

  // ============================================================
  // Foreground messages
  // ============================================================

  void _onForegroundMessage(RemoteMessage message) {
    final notif = message.notification;
    final title = notif?.title ?? 'New notification';
    final body = notif?.body ?? '';

    final messenger = FcmServiceGlobal.scaffoldMessengerKey.currentState;
    if (messenger == null) {
      // UI not ready (e.g., user just signed out). Bail silently.
      return;
    }
    messenger.clearSnackBars();
    messenger.showSnackBar(
      SnackBar(
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
            if (body.isNotEmpty) Text(body),
          ],
        ),
        duration: const Duration(seconds: 4),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  // ============================================================
  // Auth wiring
  // ============================================================

  void _onAuthStateChanged(User? user) {
    if (user == null) {
      unawaited(unregisterCurrentToken());
    } else {
      unawaited(registerTokenForUser(user.uid));
    }
  }

  // ============================================================
  // Helpers
  // ============================================================

  String _detectPlatform() {
    if (kIsWeb) return 'web';
    try {
      if (Platform.isAndroid) return 'android';
      if (Platform.isIOS) return 'ios';
      if (Platform.isMacOS) return 'macos';
    } on UnsupportedError {
      // Platform not supported in this runtime (e.g., a Linux test runner).
    }
    return 'other';
  }

  /// Lightweight app version label. Uses defaultTargetPlatform-derived
  /// strings so we don't pull in `package_info_plus` just for this.
  String? get _appVersionLabel {
    if (kIsWeb) return 'web';
    try {
      if (Platform.isAndroid) return 'android';
      if (Platform.isIOS) return 'ios';
    } on UnsupportedError {
      // ignore
    }
    return null;
  }
}

/// Static holder for the global ScaffoldMessenger key, so the FCM
/// foreground listener can surface notifications without holding a
/// BuildContext.
///
/// `main.dart` is responsible for setting [scaffoldMessengerKey] on the
/// MaterialApp and on this global; tests can leave it null.
class FcmServiceGlobal {
  FcmServiceGlobal._();

  static final GlobalKey<ScaffoldMessengerState> scaffoldMessengerKey =
      GlobalKey<ScaffoldMessengerState>();
}
