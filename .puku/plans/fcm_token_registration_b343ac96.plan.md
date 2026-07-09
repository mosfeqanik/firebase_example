---
name: FCM token registration
overview: "Wire Firebase Cloud Messaging so each authenticated user's FCM token is registered on login, refreshed on rotation, and persisted in a `users/{uid}/fcmTokens` subcollection so the app can later target or unsubscribe per user."
todos:
  - id: 1
    content: Create lib/services/fcm_service.dart with permission, getToken, refresh, and foreground listener
    status: pending
  - id: 2
    content: Create lib/models/user_token_model.dart mirroring Post model style
    status: pending
  - id: 3
    content: "Update firestore.rules to allow users/{uid} and users/{uid}/fcmTokens reads/writes"
    status: pending
  - id: 4
    content: Wire FcmService.initialize and authStateChanges in lib/main.dart and add scaffoldMessengerKey
    status: pending
  - id: 5
    content: Add Android notification channel meta-data to AndroidManifest.xml
    status: pending
  - id: 6
    content: Add UIBackgroundModes + notification description to ios/Runner/Info.plist
    status: pending
  - id: 7
    content: Run on device, verify token persists in Firestore, test rotation + logout cleanup
    status: pending
isProject: false
---

## Plan: FCM token registration

TL;DR: Initialize Firebase Messaging on app start, request notification permission, capture the FCM token, subscribe to token-refresh events, and persist tokens under `users/{uid}/fcmTokens/{token}` in Firestore so the device can later be targeted. Clean up tokens on logout. Scope is client-only (no send pipeline yet); no native platform config changes beyond what `firebase_messaging` requires (the Android & iOS Firebase config files already exist).

**Steps**

1. **Create the FCM service** at `lib/services/fcm_service.dart`. It owns: requesting permissions (`NotificationSettings`), getting the current token via `FirebaseMessaging.instance.getToken()`, listening to `onTokenRefresh`, persisting tokens to Firestore, and deleting tokens on logout. Keep all Firestore writes behind try/catch and log failures instead of throwing into the UI.

2. **Define the `UserToken` model** at `lib/models/user_token_model.dart`. Fields: `token` (string, doc id), `platform` ("android" | "ios" | "web" | "macos"), `createdAt`, `lastSeenAt`, `appVersion` (optional, from `PackageInfo` or hardcoded). Provide `fromFirestore`, `toFirestore`, and `copyWith` to mirror the `Post` model style.

3. **Firestore schema**: use a subcollection `users/{uid}/fcmTokens/{token}` (token-as-doc-id gives idempotent writes via `set(..., {merge: true})`). The parent `users/{uid}` doc can be created on first token write with `displayName`, `email`, `lastActiveAt`. Update `firestore.rules` to allow a user to read/write only their own `fcmTokens` subcollection and their own `users/{uid}` doc — keep existing `tasks` and `posts` rules untouched.

4. **Wire initialization in `lib/main.dart`**: after `Firebase.initializeApp`, instantiate `FcmService` and call `initialize()`. Use `FirebaseAuth.instance.authStateChanges()` to trigger `registerTokenForUser(uid)` on login and `unregisterCurrentToken()` on logout — this keeps token lifecycle aligned with the auth state, regardless of which page is showing. Mark `await` for permission request before calling `getToken()` so iOS doesn't silently return `null`.

5. **Add foreground message handling**: still inside `FcmService.initialize`, register `FirebaseMessaging.onMessage` to show a local `SnackBar` via a global `GlobalKey<ScaffoldMessengerState>` (added to `MaterialApp.scaffoldMessengerKey`) — keeps notifications visible without re-architecting the UI. Leave `onMessageOpenedApp` for a later "in-app inbox" task.

6. **Android native prerequisites** (no new code files, just verification): confirm `android/app/build.gradle.kts` has `com.google.gms:google-services` plugin applied (already implied by the existing `google-services.json`). Add a `<meta-data android:name="com.google.firebase.messaging.default_notification_channel_id" android:value="high_importance_channel"/>` to `android/app/src/main/AndroidManifest.xml` inside the `<application>` tag so Android 8+ shows notifications, and create the channel once in `FcmService.initialize` via `flutter_local_notifications` only if you later add rich notifications — for this scope the meta-data entry alone is enough.

7. **iOS native prerequisites**: add `UIBackgroundModes` entry `["remote-notification"]` and the `aps-environment` entitlement (automatic when using Push Notifications capability) to `ios/Runner/Info.plist` and the Runner target. Request `FirebaseMessaging.instance.requestPermission(alert: true, badge: true, sound: true)` — APNs will not deliver without this consent on iOS 10+.

8. **Manual verification**: hot restart the app, log in, then in Firebase Console → Firestore confirm `users/{uid}/fcmTokens` has a doc whose id equals the token printed by `debugPrint` in `FcmService`. Rotate the token via `FirebaseMessaging.instance.deleteToken(); await FirebaseMessaging.instance.getToken();` and confirm the old doc is removed and a new one is written (delete-then-write strategy on refresh). Log out and confirm the token doc is removed.

**Relevant files**

- `lib/services/fcm_service.dart` *(new)* — permission, token fetch/refresh, persistence, foreground listener
- `lib/models/user_token_model.dart` *(new)* — model for the token subcollection
- `lib/main.dart` *(edit)* — init FCM, wire to `authStateChanges`, add `scaffoldMessengerKey`
- `lib/pages/home_page.dart` *(read-only reference)* — already exposes auth via `FirebaseAuth.instance.currentUser`; no edits needed
- `firestore.rules` *(edit)* — add `users` and `users/{uid}/fcmTokens` match blocks
- `android/app/src/main/AndroidManifest.xml` *(edit)* — add notification channel meta-data
- `ios/Runner/Info.plist` *(edit)* — add `UIBackgroundModes` and notification description string
- `pubspec.yaml` *(read-only)* — `firebase_messaging ^16.4.1` already declared

**Diagrams**

```mermaid
flowchart LR
  AppStart[App start] --> InitFB[Firebase.initializeApp]
  InitFB --> InitFCM[FcmService.initialize]
  InitFCM --> Perm[Request notification permission]
  Perm --> Token[getToken]
  Token --> FS[(Firestore: users/uid/fcmTokens)]
  InitFCM --> Listen[onTokenRefresh stream]
  Listen --> Upsert[Upsert token doc]
  Auth[authStateChanges] --> Login[login event]
  Login --> Register[registerTokenForUser]
  Auth --> Logout[logout event]
  Logout --> Cleanup[Delete current token doc]
```

```mermaid
sequenceDiagram
  participant App as Flutter App
  participant Auth as Firebase Auth
  participant FCM as Firebase Messaging
  participant FS as Firestore

  App->>Auth: authStateChanges
  Auth-->>App: signed-in (uid)
  App->>FCM: requestPermission()
  FCM-->>App: granted
  App->>FCM: getToken()
  FCM-->>App: token
  App->>FS: set users/uid/fcmTokens/token { lastSeenAt, platform }
  FCM-->>App: onTokenRefresh(newToken)
  App->>FS: delete old token doc
  App->>FS: set new token doc
  Auth-->>App: signed-out
  App->>FS: delete current token doc
```

```mermaid
erDiagram
  USERS ||--o{ FCM_TOKENS : "has"
  USERS {
    string uid PK
    string email
    string displayName
    timestamp lastActiveAt
  }
  FCM_TOKENS {
    string token PK
    string platform
    timestamp createdAt
    timestamp lastSeenAt
    string appVersion
  }
```

**Verification**

1. `flutter pub get` succeeds (no new packages — `firebase_messaging` already in `pubspec.yaml`).
2. Run on a real Android device or emulator with Google Play Services; log in; confirm `users/{uid}/fcmTokens/{token}` appears in Firestore.
3. From Firebase Console → Cloud Messaging → "Send test message", paste the printed token, send, and verify the foreground `SnackBar` shows.
4. Force-rotate the token (call `deleteToken` then `getToken`) and confirm the previous doc is removed and replaced.
5. Log out, then re-query Firestore — the token doc for that uid must be gone.
6. Apply `firestore.rules` and confirm a second logged-in user cannot read or write another user's `fcmTokens` subcollection (write a quick `FutureBuilder` test or check in the Rules Playground).
