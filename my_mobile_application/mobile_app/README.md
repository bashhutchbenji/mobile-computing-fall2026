Wrestling App
---------------------------------------------------------------------------------------------------------------------------
A mobile app for wrestling teams, built with Flutter for my CSE 410 Mobile Computing final project.

It helps a coach or team manager run matches, track wrestlers, and practice. It also has a team forum and an AI coach that answers wrestling questions.

What the app can do
---------------------------------------------------------------------------------------------------------------------------
Accounts: sign up, log in, and log out with an email and password.

Scoreboard: pick a red and a green wrestler, run a 3-period match clock (3 min, 2 min, 2 min), add points, and save the result.

Team Roster: add wrestlers, see their weight class and record, take a photo of a wrestler with the camera, and delete wrestlers.

Stats: team records sorted by wins, plus match history.
Stance in Motion: a drill timer you can set up to 10 minutes.

Trivia: sports trivia questions from the Open Trivia DB API, with loading, error (Try again), empty, and data states, and pull-to-refresh.

Forum: posts shared by all users. You can delete your own posts.
AI Coach: type a wrestling question and get an answer from Gemini.

Account: shows who is logged in and has the Log out button.

The Streak page is a placeholder for a future feature.

How it works
---------------------------------------------------------------------------------------------------------------------------
Flutter and Dart for the app.

Provider keeps the shared app data in one place (WrestlingModel), so screens do not pass data to each other.

Firebase Authentication handles accounts.

Cloud Firestore stores each user's roster, match history, and wrestler photos, and the shared forum posts.

Camera (device feature) uses the image_picker package.

AI feature uses Firebase AI Logic (the firebase_ai package) with Gemini.

API is Open Trivia DB, used with the http package.

Keys and security

There is no AI key in the app. Firebase AI Logic keeps the Gemini key on Google's servers.

The Firebase settings file (lib/firebase_options.dart) is not in this repository. You create your own with the steps below.
Firestore security rules make sure each user can only reach their own data. Forum posts can be read by any signed-in user and deleted only by the person who wrote them.

How to run it
---------------------------------------------------------------------------------------------------------------------------
You need Flutter and a Firebase account.

Download the code and open the app folder:
git clone https://github.com/bashhutchbenji/mobile-computing-fall2026.git

cd mobile-computing-fall2026/my_mobile_application/mobile_app

flutter pub get

In the Firebase console, create a project, then:

Turn on Authentication, then Email/Password.

Create a Firestore Database.

Open AI Services, then AI Logic, then Get started, and choose the Gemini Developer API.

Connect the app to your project. This creates lib/firebase_options.dart:
dart pub global activate flutterfire_cli

flutterfire configure


In Firestore, open the Rules tab, paste these rules, and click Publish:

rules_version = '2';
service cloud.firestore {
  match /databases/{database}/documents {
    match /users/{userId}/{document=**} {
      allow read, write: if request.auth != null
                         && request.auth.uid == userId;
    }
    match /forum/{postId} {
      allow read: if request.auth != null;
      allow create: if request.auth != null
                    && request.resource.data.uid == request.auth.uid
                    && request.resource.data.text is string
                    && request.resource.data.text.size() > 0
                    && request.resource.data.text.size() <= 500;
      allow delete: if request.auth != null
                    && resource.data.uid == request.auth.uid;
    }
  }
}
Run the app:

flutter run

Known limits
---------------------------------------------------------------------------------------------------------------------------
The Streak page is empty.
The AI Coach uses its built-in knowledge, so answers about current rankings can be out of date. The free AI quota can also run out.
There is no password reset or email verification.
Wrestlers cannot be edited after they are added.
About

Made by Bash (GitHub: bashhutchbenji) for CSE 410 Mobile Computing.
