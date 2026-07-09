import 'package:cloud_firestore/cloud_firestore.dart';

/// Represents a single FCM device token registered for a user.
///
/// Stored under `users/{uid}/fcmTokens/{token}` in Firestore, using the
/// token string itself as the document ID. This makes writes idempotent
/// (`set` vs `create`) and makes token refresh atomic.
class UserToken {
  /// The FCM device token. Also used as the Firestore document ID.
  final String token;

  /// Platform the token belongs to: "android", "ios", "web", "macos",
  /// or "other" when detection fails.
  final String platform;

  /// When this token doc was first written.
  final DateTime createdAt;

  /// When this token was last seen (refreshed or re-registered).
  final DateTime lastSeenAt;

  /// Optional app version captured at registration time, useful for
  /// pruning old tokens from the console.
  final String? appVersion;

  UserToken({
    required this.token,
    required this.platform,
    required this.createdAt,
    required this.lastSeenAt,
    this.appVersion,
  });

  /// Create a UserToken from a Firestore document.
  factory UserToken.fromFirestore(
    DocumentSnapshot<Map<String, dynamic>> doc,
  ) {
    final data = doc.data() ?? {};
    return UserToken(
      token: doc.id,
      platform: data['platform'] ?? 'other',
      createdAt: _toDate(data['createdAt']),
      lastSeenAt: _toDate(data['lastSeenAt']),
      appVersion: data['appVersion'] as String?,
    );
  }

  /// Create a UserToken from a raw map (useful for the refresh stream
  /// where the platform may not be in Firestore yet).
  factory UserToken.fromMap(Map<String, dynamic> map) {
    return UserToken(
      token: map['token'] as String,
      platform: map['platform'] as String? ?? 'other',
      createdAt: map['createdAt'] is Timestamp
          ? (map['createdAt'] as Timestamp).toDate()
          : DateTime.now(),
      lastSeenAt: map['lastSeenAt'] is Timestamp
          ? (map['lastSeenAt'] as Timestamp).toDate()
          : DateTime.now(),
      appVersion: map['appVersion'] as String?,
    );
  }

  /// Convert to Firestore map. Token is NOT included because it is the
  /// document ID.
  Map<String, dynamic> toFirestore() {
    return {
      'platform': platform,
      'createdAt': Timestamp.fromDate(createdAt),
      'lastSeenAt': Timestamp.fromDate(lastSeenAt),
      'appVersion': appVersion,
    };
  }

  UserToken copyWith({
    String? token,
    String? platform,
    DateTime? createdAt,
    DateTime? lastSeenAt,
    String? appVersion,
  }) {
    return UserToken(
      token: token ?? this.token,
      platform: platform ?? this.platform,
      createdAt: createdAt ?? this.createdAt,
      lastSeenAt: lastSeenAt ?? this.lastSeenAt,
      appVersion: appVersion ?? this.appVersion,
    );
  }

  static DateTime _toDate(dynamic value) {
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    return DateTime.now();
  }

  @override
  String toString() =>
      'UserToken(platform: $platform, lastSeenAt: $lastSeenAt)';
}
