# TapIn

Workforce attendance app for companies. One administrator manages the whole
company, employees mark Gate In, break and Gate Out from their own phones,
and the administrator sees every update live.

Made by Muhammad Saad Jadoon.

## Features

- Splash animation, premium sign-in, create company account, join company
- Administrator dashboard: today at a glance, live activity, today's team,
  last 7 days
- Live activity per employee on its own screen
- Employees: create accounts, edit, disable, delete permanently
- Gate In and Gate Out only between 9:00 AM and 9:00 PM
- Expected Gate Out is capped at 9:00 PM, automatic Gate Out at 9:00 PM
- 8 hour shift including a 60 minute break, break start and end by tap
- Late, shortfall and penalty calculation, absence penalty Rs 1,000 per day
- Office location lock: attendance only inside the office radius
- Calendar with a full report for every date, day and month PDF reports
- Month-end report with salary, deductions, overtime and net payable
- Notifications for late, absent, break over time and cloud problems
- Owner controls: pause company access, delete company
- Firebase Authentication users and Cloud Firestore sync, members only rules
- Session stays signed in, back button returns to the home tab

## Technology

- Flutter and Dart
- Firebase Authentication and Cloud Firestore through the REST API
- shared_preferences for local storage, geolocator for the office lock

## Run

```
flutter pub get
flutter run
```

## Build APK

```
flutter build apk --release
```

The APK is created at `build/app/outputs/flutter-apk/app-release.apk`.
A GitHub Actions workflow is included: push to `main` and download the
TapIn-APK artifact from the Actions tab.

## Firebase setup

1. Create a Firebase project.
2. Enable Authentication, Email/Password sign-in.
3. Create a Firestore database.
4. Publish these rules. The `resource == null` lines are required for the
   first connection, when the company document does not exist yet. If an
   older company document already exists without a `members` field, tap
   Save and Sync Now once under the current rules first, then publish these:

```
rules_version = '2';
service cloud.firestore {
  match /databases/{database}/documents {
    match /companies/{code} {
      allow get: if request.auth != null
        && (resource == null
          || request.auth.uid in resource.data.get('members', []));
      allow create, update: if request.auth != null
        && (resource == null
          || request.auth.uid in resource.data.get('members', []))
        && request.auth.uid in request.resource.data.get('members', []);
      allow delete: if request.auth != null
        && request.auth.uid in resource.data.get('members', []);
    }
  }
}
```

5. In the app: create the company account, then Settings, Cloud Sync,
   enter Project ID, API Key, a private Company Code, your email and
   password, and tap Save and Sync Now.
6. Share the setup code with employees. They join with Join Your Company,
   their username and password.

Keep App Check enforcement off until the app is published on the Play Store
with Play Integrity.
