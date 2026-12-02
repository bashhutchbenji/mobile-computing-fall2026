import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_ai/firebase_ai.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:image_picker/image_picker.dart';
import 'package:provider/provider.dart';

// Created for you by the `flutterfire configure` command.
import 'firebase_options.dart';

//wrestler model. Each wrestler is one document in Firestore at
//users/{uid}/wrestlers/{id}. The optional photo is a small compressed
//picture stored as text (base64).
class Wrestler {
  final String id;
  final String name;
  final int weight;
  final int wins;
  final int losses;
  final String? photo;

  Wrestler({
    required this.id,
    required this.name,
    required this.weight,
    required this.wins,
    required this.losses,
    this.photo,
  });

  // The photo as bytes you can show with MemoryImage (null if no photo).
  Uint8List? get photoBytes {
    final String? p = photo;
    if (p == null || p.isEmpty) return null;
    try {
      return base64Decode(p);
    } catch (_) {
      return null;
    }
  }

  factory Wrestler.fromDoc(QueryDocumentSnapshot<Map<String, dynamic>> doc) {
    final Map<String, dynamic> data = doc.data();
    return Wrestler(
      id: doc.id,
      name: data['name'] as String? ?? '',
      weight: (data['weight'] as num?)?.toInt() ?? 0,
      wins: (data['wins'] as num?)?.toInt() ?? 0,
      losses: (data['losses'] as num?)?.toInt() ?? 0,
      photo: data['photo'] as String?,
    );
  }
}

// Looks up a wrestler in a list by id (returns null if it is not there).
Wrestler? _findWrestler(List<Wrestler> list, String? id) {
  for (final Wrestler w in list) {
    if (w.id == id) return w;
  }
  return null;
}

// A finished match, stored at users/{uid}/matches/{id}. It keeps the
// names so the history still reads correctly if a wrestler is deleted.
class MatchResult {
  final String redName;
  final String greenName;
  final int redScore;
  final int greenScore;

  MatchResult({
    required this.redName,
    required this.greenName,
    required this.redScore,
    required this.greenScore,
  });

  String get winnerName => redScore > greenScore ? redName : greenName;
  String get loserName => redScore > greenScore ? greenName : redName;

  factory MatchResult.fromDoc(QueryDocumentSnapshot<Map<String, dynamic>> doc) {
    final Map<String, dynamic> data = doc.data();
    return MatchResult(
      redName: data['redName'] as String? ?? '',
      greenName: data['greenName'] as String? ?? '',
      redScore: (data['redScore'] as num?)?.toInt() ?? 0,
      greenScore: (data['greenScore'] as num?)?.toInt() ?? 0,
    );
  }
}

// One forum post. Each post is a document in the top-level Firestore
// collection "forum", so every logged-in user sees the same posts.
class ForumPost {
  final String id; // the Firestore document id
  final String text;
  final String author; // the part of the email before the @
  final String uid; // who wrote it (used to allow deleting your own posts)
  final DateTime createdAt;

  ForumPost({
    required this.id,
    required this.text,
    required this.author,
    required this.uid,
    required this.createdAt,
  });

  factory ForumPost.fromDoc(QueryDocumentSnapshot<Map<String, dynamic>> doc) {
    final Map<String, dynamic> data = doc.data();
    return ForumPost(
      id: doc.id,
      text: data['text'] as String? ?? '',
      author: data['author'] as String? ?? 'someone',
      uid: data['uid'] as String? ?? '',
      createdAt: (data['createdAt'] as Timestamp?)?.toDate() ?? DateTime.now(),
    );
  }
}

//Trivia question model. The API returns the correct answer and a list of wrong answers, which we combine and shuffle.
class TriviaQuestion {
  final String question;
  final String correctAnswer;
  final List<String> answers; // correct + wrong answers, shuffled

  TriviaQuestion({
    required this.question,
    required this.correctAnswer,
    required this.answers,
  });

  //I had to get help from AI to write this fromJson method.
  //It decodes the URL-encoded strings and shuffles the answers.

  factory TriviaQuestion.fromJson(Map<String, dynamic> json) {
    String decode(String s) => Uri.decodeComponent(s);

    final String correct = decode(json['correct_answer'] as String);
    final List<String> answers =
        (json['incorrect_answers'] as List<dynamic>)
            .map((a) => decode(a as String))
            .toList()
          ..add(correct)
          ..shuffle();

    return TriviaQuestion(
      question: decode(json['question'] as String),
      correctAnswer: correct,
      answers: answers,
    );
  }
}

// The trivia screen shows one of four things depending on this status.
enum TriviaStatus { loading, error, empty, data }

// Provider model. It handles login, gives screens their Firestore streams
// (roster, match history, forum), runs the camera and the AI Ask the Coach feature, and holds the
// scoreboard, clocks, and trivia questions. All screens read from this model.
class WrestlingModel extends ChangeNotifier {
  final FirebaseAuth _auth = FirebaseAuth.instance;
  final FirebaseFirestore _db = FirebaseFirestore.instance;
  StreamSubscription<User?>? _authSub;

  // The model listens to login changes, so when someone logs in or out the
  // forum stream switches on or off.
  WrestlingModel() {
    _authSub = _auth.authStateChanges().listen(_onAuthChanged);
  }

  // ---------- Accounts ----------
  String? _uid;
  String? _email;

  String? get email => _email;

  // Turns a Firebase error code into a message a person can read.
  String _authMessage(FirebaseAuthException e) {
    switch (e.code) {
      case 'invalid-email':
        return 'That email address is not valid.';
      case 'user-not-found':
      case 'wrong-password':
      case 'invalid-credential':
        return 'Incorrect email or password.';
      case 'user-disabled':
        return 'This account has been disabled.';
      case 'email-already-in-use':
        return 'An account already exists for that email. Try logging in.';
      case 'weak-password':
        return 'That password is too weak. Use at least 6 characters.';
      case 'network-request-failed':
        return 'No internet connection. Check your network and try again.';
      case 'too-many-requests':
        return 'Too many attempts. Please wait a moment and try again.';
      case 'operation-not-allowed':
        return 'Email/password sign-in is not turned on in Firebase.';
      default:
        return 'Something went wrong (${e.code}). Please try again.';
    }
  }

  // Each of these returns null on success, or a readable error message.
  Future<String?> signUp(String email, String password) async {
    try {
      await _auth.createUserWithEmailAndPassword(
        email: email.trim(),
        password: password,
      );
      return null;
    } on FirebaseAuthException catch (e) {
      return _authMessage(e);
    } catch (_) {
      return 'Something went wrong. Please try again.';
    }
  }

  Future<String?> signIn(String email, String password) async {
    try {
      await _auth.signInWithEmailAndPassword(
        email: email.trim(),
        password: password,
      );
      return null;
    } on FirebaseAuthException catch (e) {
      return _authMessage(e);
    } catch (_) {
      return 'Something went wrong. Please try again.';
    }
  }

  Future<void> signOut() async {
    await _auth.signOut();
  }

  // Runs whenever someone logs in or out.
  void _onAuthChanged(User? user) {
    _uid = user?.uid;
    _email = user?.email;

    // Forget anything picked by the previous user.
    _redId = null;
    _greenId = null;
    _selectedWrestlerId = null;
    _askLoading = false;
    _askQuestion = '';
    _askAnswer = null;
    _askError = null;
    _timer?.cancel();
    _running = false;
    _periodIndex = 0;
    _secondsLeft = periodLengths[0];
    _redScore = 0;
    _greenScore = 0;

    // The roster and history streams follow whoever is logged in.
    _ensureUserStreams();

    if (user == null) {
      _forumStream = Stream<List<ForumPost>>.empty();
    } else {
      // Shared forum, newest first.
      _forumStream = _db
          .collection('forum')
          .orderBy('createdAt', descending: true)
          .limit(100)
          .snapshots()
          .map((snap) => snap.docs.map(ForumPost.fromDoc).toList());
    }
    notifyListeners();
  }

  // ---------- Cloud data: forum ----------
  // Created once per login (not on every rebuild).
  Stream<List<ForumPost>> _forumStream = Stream<List<ForumPost>>.empty();
  Stream<List<ForumPost>> get forumStream => _forumStream;

  String? get uid => _uid;

  // Cloud writes finish when the server answers, which can take a while
  // with a bad connection. The screen already updates from the local copy,
  // so we do not wait here. Errors are printed to the console.
  void _fireAndForget(Future<dynamic> write) {
    write.then<void>(
      (_) {},
      onError: (Object e) {
        debugPrint('Cloud write failed: $e');
      },
    );
  }

  // Adds a post to the forum in the cloud.
  void postMessage(String text) {
    final String? uid = _uid;
    if (uid == null) return;
    final String author = (_email ?? 'someone').split('@').first;
    _fireAndForget(
      _db.collection('forum').add({
        'text': text,
        'author': author,
        'uid': uid,
        'createdAt': Timestamp.now(),
      }),
    );
  }

  // Deletes one of your own posts.
  void deletePost(String id) {
    _fireAndForget(_db.collection('forum').doc(id).delete());
  }

  // ---------- Cloud data: roster and match history ----------
  // Created once per login so the StreamBuilders do not re-subscribe.
  Stream<List<Wrestler>> _rosterStream = Stream<List<Wrestler>>.empty();
  Stream<List<MatchResult>> _historyStream = Stream<List<MatchResult>>.empty();
  String? _streamsUid; // whose data the two streams above are showing

  // Makes sure the roster and history streams belong to whoever is logged
  // in right now. It asks Firebase directly instead of waiting for the
  // login event, so the streams can never be left empty by mistake.
  void _ensureUserStreams() {
    final String? uid = _auth.currentUser?.uid;
    if (uid == _streamsUid) return; // already showing this user's data
    _streamsUid = uid;

    if (uid == null) {
      _rosterStream = Stream<List<Wrestler>>.empty();
      _historyStream = Stream<List<MatchResult>>.empty();
      return;
    }

    final DocumentReference<Map<String, dynamic>> userDoc = _db
        .collection('users')
        .doc(uid);

    // Stream.multi gives every screen that listens its own fresh Firestore
    // listener. A plain shared stream only sends data to the first listener,
    // so a screen opened later would wait forever.
    _rosterStream = Stream<List<Wrestler>>.multi((controller) {
      final StreamSubscription<List<Wrestler>> sub = userDoc
          .collection('wrestlers')
          .orderBy('weight')
          .snapshots()
          .map((snap) => snap.docs.map(Wrestler.fromDoc).toList())
          .listen(
            controller.add,
            onError: controller.addError,
            onDone: controller.close,
          );
      controller.onCancel = sub.cancel;
    });

    _historyStream = Stream<List<MatchResult>>.multi((controller) {
      final StreamSubscription<List<MatchResult>> sub = userDoc
          .collection('matches')
          .orderBy('createdAt', descending: true)
          .snapshots()
          .map((snap) => snap.docs.map(MatchResult.fromDoc).toList())
          .listen(
            controller.add,
            onError: controller.addError,
            onDone: controller.close,
          );
      controller.onCancel = sub.cancel;
    });
  }

  Stream<List<Wrestler>> get rosterStream {
    _ensureUserStreams();
    return _rosterStream;
  }

  Stream<List<MatchResult>> get historyStream {
    _ensureUserStreams();
    return _historyStream;
  }

  CollectionReference<Map<String, dynamic>>? get _wrestlersRef {
    final String? uid = _auth.currentUser?.uid;
    if (uid == null) return null;
    return _db.collection('users').doc(uid).collection('wrestlers');
  }

  CollectionReference<Map<String, dynamic>>? get _matchesRef {
    final String? uid = _auth.currentUser?.uid;
    if (uid == null) return null;
    return _db.collection('users').doc(uid).collection('matches');
  }

  // The id of the wrestler shown on the detail screen.
  String? _selectedWrestlerId;
  String? get selectedWrestlerId => _selectedWrestlerId;

  // Adds a new wrestler to this user's roster in the cloud.
  void addWrestler(String name, int weight) {
    final CollectionReference<Map<String, dynamic>>? ref = _wrestlersRef;
    if (ref == null) return;
    _fireAndForget(
      ref.add({
        'name': name,
        'weight': weight,
        'wins': 0,
        'losses': 0,
        'createdAt': Timestamp.now(),
      }),
    );
  }

  // Removes a wrestler from the roster in the cloud.
  void deleteWrestler(String id) {
    final CollectionReference<Map<String, dynamic>>? ref = _wrestlersRef;
    if (ref == null) return;
    if (_redId == id) _redId = null;
    if (_greenId == id) _greenId = null;
    _fireAndForget(ref.doc(id).delete());
    notifyListeners();
  }

  // Selects a wrestler for the detail screen.
  void selectWrestler(String id) {
    _selectedWrestlerId = id;
    notifyListeners();
  }

  // ---------- Device feature: camera ----------
  // Opens the camera, shrinks the picture, and saves it on the wrestler's
  // document. Returns an error message, or null if it worked or was cancelled.
  Future<String?> takePhoto(String wrestlerId) async {
    final CollectionReference<Map<String, dynamic>>? ref = _wrestlersRef;
    if (ref == null) return 'You are not logged in.';
    try {
      final XFile? shot = await ImagePicker().pickImage(
        source: ImageSource.camera,
        maxWidth: 256,
        maxHeight: 256,
        imageQuality: 60,
      );
      if (shot == null) return null; // the user closed the camera
      final Uint8List bytes = await shot.readAsBytes();
      _fireAndForget(
        ref.doc(wrestlerId).update({'photo': base64Encode(bytes)}),
      );
      return null;
    } catch (_) {
      return 'Could not use the camera. Check the camera permission.';
    }
  }

  // ---------- AI model name ----------
  // There is no API key in the app. Firebase AI Logic holds it on Google's
  // side and only lets our Firebase project call it.
  // If the console says the model is not found, change this name.
  static const String coachModelName = 'gemini-3.5-flash-lite';

  // ---------- AI feature: wrestling questions (Gemini + Google Search) ----------
  // The "Ask the Coach" page sends a typed question to Gemini. Google Search
  // is turned on as a tool so it can look up current rankings and records
  // instead of guessing from old training data. Still no API key in the app.
  static const bool useSearch = false;
  bool _askLoading = false;
  String _askQuestion = '';
  String? _askAnswer;
  String? _askError;

  bool get askLoading => _askLoading;
  String get askQuestion => _askQuestion;
  String? get askAnswer => _askAnswer;
  String? get askError => _askError;

  Future<void> askWrestlingQuestion(String question) async {
    final String q = question.trim();
    if (q.isEmpty || _askLoading) return;
    _askLoading = true;
    _askQuestion = q;
    _askAnswer = null;
    _askError = null;
    notifyListeners();

    try {
      final String lookupRule = useSearch
          ? 'Use Google Search for anything current, like rankings, records, '
                'and results, and say which source and date the information is '
                'from. '
          : 'You cannot look things up, so for current rankings, records, and '
                'results say your information may be out of date and suggest '
                'checking a current source such as NCAA.com or FloWrestling. ';

      final String prompt =
          'You are a helpful wrestling assistant for a wrestling team app. '
          'Answer the question below about wrestling (college, high school, '
          'freestyle, and Olympic wrestling). If the question is not about '
          'wrestling, politely say you can only answer wrestling questions. '
          '$lookupRule'
          'If you are not sure, say so instead of guessing. '
          'Keep the answer under 120 words. Plain text only, no markdown.\n\n'
          'Question: $q';

      final GenerativeModel ai = FirebaseAI.googleAI().generativeModel(
        model: coachModelName,
        tools: useSearch ? [Tool.googleSearch()] : null,
      );
      final GenerateContentResponse response = await ai
          .generateContent([Content.text(prompt)])
          .timeout(const Duration(seconds: 60));

      final String? text = response.text?.trim();
      if (text == null || text.isEmpty) {
        _askError = 'The coach had no answer. Try again.';
      } else {
        _askAnswer = text;
      }
    } on TimeoutException {
      _askError =
          'The coach took too long. Check your connection and try again.';
    } catch (e) {
      debugPrint('Ask the coach error: $e');
      _askError = 'The AI coach is not available right now.\n\nDetails: $e';
    }

    _askLoading = false;
    notifyListeners();
  }

  // The match has 3 periods: 3 minutes, then 2 minutes, then 2 minutes.
  static const List<int> periodLengths = [180, 120, 120];

  // The wrestlers on each side of the match (by id), their scores, the
  // current period, and the time left in it.
  String? _redId;
  String? _greenId;
  int _redScore = 0;
  int _greenScore = 0;
  int _periodIndex = 0; // 0 = period 1
  int _secondsLeft = periodLengths[0];
  bool _running = false;
  Timer? _timer;

  String? get redId => _redId;
  String? get greenId => _greenId;
  int get redScore => _redScore;
  int get greenScore => _greenScore;
  int get secondsLeft => _secondsLeft;
  bool get running => _running;
  int get period => _periodIndex + 1; // shown to the user as 1, 2, or 3
  int get totalPeriods => periodLengths.length;
  bool get isLastPeriod => _periodIndex == periodLengths.length - 1;

  void selectRed(String? id) {
    _redId = id;
    notifyListeners();
  }

  void selectGreen(String? id) {
    _greenId = id;
    notifyListeners();
  }

  // Adds points to the red side of the match.
  void addRedPoints(int points) {
    _redScore += points;
    notifyListeners();
  }

  // Adds points to the green side of the match.
  void addGreenPoints(int points) {
    _greenScore += points;
    notifyListeners();
  }

  // Toggles the match clock between running and paused.
  // When the time in a period reaches 0 the clock stops; the user taps
  // "Next Period" to start the next one.
  void toggleClock() {
    if (_running) {
      _timer?.cancel();
      _running = false;
    } else {
      if (_secondsLeft == 0) return;
      _running = true;
      _timer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (_secondsLeft <= 1) {
          t.cancel();
          _secondsLeft = 0;
          _running = false;
        } else {
          _secondsLeft -= 1;
        }
        notifyListeners();
      });
    }
    notifyListeners();
  }

  // Moves to the next period: stops the clock and loads that period's time.
  void nextPeriod() {
    if (isLastPeriod) return;
    _timer?.cancel();
    _running = false;
    _periodIndex += 1;
    _secondsLeft = periodLengths[_periodIndex];
    notifyListeners();
  }

  // Resets the match: back to period 1, scores cleared, clock stopped.
  void resetMatch() {
    _timer?.cancel();
    _running = false;
    _periodIndex = 0;
    _secondsLeft = periodLengths[0];
    _redScore = 0;
    _greenScore = 0;
    notifyListeners();
  }

  // Finishes the match and saves it to the cloud: one new match document,
  // +1 win for the winner, +1 loss for the loser, sent together as a batch.
  // Returns an error message if the match cannot be finished.
  String? finishMatch(List<Wrestler> roster) {
    final Wrestler? red = _findWrestler(roster, _redId);
    final Wrestler? green = _findWrestler(roster, _greenId);

    if (red == null || green == null) {
      return 'Pick a wrestler for both sides first.';
    }
    if (red.id == green.id) {
      return 'Pick two different wrestlers.';
    }
    if (_redScore == _greenScore) {
      return 'The match cannot end tied.';
    }

    final CollectionReference<Map<String, dynamic>>? wrestlers = _wrestlersRef;
    final CollectionReference<Map<String, dynamic>>? matches = _matchesRef;
    if (wrestlers == null || matches == null) {
      return 'You are not logged in.';
    }

    final Wrestler winner = _redScore > _greenScore ? red : green;
    final Wrestler loser = _redScore > _greenScore ? green : red;

    final WriteBatch batch = _db.batch();
    batch.set(matches.doc(), {
      'redName': red.name,
      'greenName': green.name,
      'redScore': _redScore,
      'greenScore': _greenScore,
      'createdAt': Timestamp.now(),
    });
    batch.update(wrestlers.doc(winner.id), {'wins': FieldValue.increment(1)});
    batch.update(wrestlers.doc(loser.id), {'losses': FieldValue.increment(1)});
    _fireAndForget(batch.commit());

    _redId = null;
    _greenId = null;
    resetMatch();
    return null;
  }

  //Trivia API data. The model holds the questions, the chosen answers, and the current status (loading, error, empty, or data).
  TriviaStatus _triviaStatus = TriviaStatus.loading;
  List<TriviaQuestion> _trivia = [];
  final Map<int, String> _chosen = {}; // question index -> answer picked

  TriviaStatus get triviaStatus => _triviaStatus;
  UnmodifiableListView<TriviaQuestion> get trivia =>
      UnmodifiableListView(_trivia);
  String? chosenAnswer(int index) => _chosen[index];

  int get triviaScore {
    int score = 0;
    _chosen.forEach((index, answer) {
      if (_trivia[index].correctAnswer == answer) score += 1;
    });
    return score;
  }

  void chooseAnswer(int index, String answer) {
    if (_chosen.containsKey(index)) return; // already answered
    _chosen[index] = answer;
    notifyListeners();
  }

  // Called when the trivia screen opens: shows the spinner first.
  Future<void> loadTrivia() async {
    _trivia = [];
    _chosen.clear();
    _triviaStatus = TriviaStatus.loading;
    notifyListeners();

    final bool ok = await _fetchTrivia();
    if (!ok) {
      _triviaStatus = TriviaStatus.error;
      notifyListeners();
    }
  }

  // Called by pull-to-refresh. Returns false if it failed. If we already
  // have questions we keep showing them instead of an error screen.
  Future<bool> refreshTrivia() async {
    final bool ok = await _fetchTrivia();
    if (!ok && _trivia.isEmpty) {
      _triviaStatus = TriviaStatus.error;
      notifyListeners();
    }
    return ok;
  }

  // Does the actual request. Returns true on success, false on failure.
  Future<bool> _fetchTrivia() async {
    try {
      // Fetch trivia questions from the Open Trivia Database API.
      final http.Response response = await http
          .get(
            Uri.parse(
              'https://opentdb.com/api.php?amount=10&category=21&type=multiple&encode=url3986',
            ),
          )
          .timeout(const Duration(seconds: 10));

      if (response.statusCode != 200) return false;

      final Map<String, dynamic> body =
          jsonDecode(response.body) as Map<String, dynamic>;

      // 0 = success, 1 = no results. Anything else (like 5, too many
      // requests) counts as a failure.
      final int code = body['response_code'] as int;
      if (code != 0 && code != 1) return false;

      // Parse the list of trivia questions from the API response.
      final List<dynamic> results = body['results'] as List<dynamic>;
      _trivia = results
          .map((item) => TriviaQuestion.fromJson(item as Map<String, dynamic>))
          .toList();
      _chosen.clear();
      _triviaStatus = _trivia.isEmpty ? TriviaStatus.empty : TriviaStatus.data;
      notifyListeners();
      return true;
    } catch (_) {
      // Handle any exceptions that occur during the API request or parsing.
      return false;
    }
  }

  // Stance in motion: drill timer (up to 10 minutes)
  static const int stanceMinSeconds = 15;
  static const int stanceMaxSeconds = 600; // 10:00

  int _stanceDuration = 60;
  int _stanceSecondsLeft = 60;
  bool _stanceRunning = false;
  Timer? _stanceTimer;

  int get stanceDuration => _stanceDuration;
  int get stanceSecondsLeft => _stanceSecondsLeft;
  bool get stanceRunning => _stanceRunning;

  // Sets the duration of the stance drill. Only allowed while the timer is stopped.
  void setStanceDuration(int seconds) {
    if (_stanceRunning) return;
    _stanceDuration = seconds.clamp(stanceMinSeconds, stanceMaxSeconds).toInt();
    _stanceSecondsLeft = _stanceDuration;
    notifyListeners();
  }

  // Toggles the stance drill between running and paused.
  void toggleStance() {
    if (_stanceRunning) {
      _stanceTimer?.cancel();
      _stanceRunning = false;
    } else {
      if (_stanceSecondsLeft == 0) {
        _stanceSecondsLeft = _stanceDuration; // start over after finishing
      }
      _stanceRunning = true;
      _stanceTimer = Timer.periodic(const Duration(seconds: 1), (t) {
        if (_stanceSecondsLeft <= 1) {
          t.cancel();
          _stanceSecondsLeft = 0;
          _stanceRunning = false;
        } else {
          _stanceSecondsLeft -= 1;
        }
        notifyListeners();
      });
    }
    notifyListeners();
  }

  // Resets the stance drill, stopping the timer and clearing the remaining time.
  void resetStance() {
    _stanceTimer?.cancel();
    _stanceRunning = false;
    _stanceSecondsLeft = _stanceDuration;
    notifyListeners();
  }

  // Cleans up the timers and the login listener when the model is disposed.
  @override
  void dispose() {
    _authSub?.cancel();
    _timer?.cancel();
    _stanceTimer?.cancel();
    super.dispose();
  }
}

// This is the entry point of the application.
// It starts Firebase, then creates the WrestlingModel and runs the app.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);

  runApp(
    ChangeNotifierProvider(
      create: (context) => WrestlingModel(),
      child: const WrestlingApp(),
    ),
  );
}

// The main application widget.
// It sets up the MaterialApp with the theme and the auth gate.
class WrestlingApp extends StatelessWidget {
  const WrestlingApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Wrestling App',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorSchemeSeed: const Color(0xFFB71C1C), // deep red
        fontFamily: 'Roboto',
      ),
      home: const AuthGate(),
    );
  }
}

// The auth gate. It listens to Firebase and shows the app when someone is
// logged in, or the login screen when nobody is.
class AuthGate extends StatelessWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<User?>(
      stream: FirebaseAuth.instance.authStateChanges(),
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.waiting) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }
        if (snapshot.hasData) {
          return const HomePage();
        }
        return const LoginPage();
      },
    );
  }
}

// The login / sign-up page.
// This is a StatefulWidget only for the form itself (text boxes, the
// loading spinner, and the error message). Logging in goes through the model.
class LoginPage extends StatefulWidget {
  const LoginPage({super.key});

  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final TextEditingController emailController = TextEditingController();
  final TextEditingController passwordController = TextEditingController();
  bool isLogin = true; // false means sign-up mode
  bool loading = false;
  String? error;

  @override
  void dispose() {
    emailController.dispose();
    passwordController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final String email = emailController.text.trim();
    final String password = passwordController.text;

    if (email.isEmpty || password.isEmpty) {
      setState(() => error = 'Please enter your email and password.');
      return;
    }

    setState(() {
      loading = true;
      error = null;
    });

    final WrestlingModel model = context.read<WrestlingModel>();
    final String? problem = isLogin
        ? await model.signIn(email, password)
        : await model.signUp(email, password);

    // When it works, the auth gate swaps this page for the app, so only
    // update the screen if we are still here (meaning it failed).
    if (!mounted) return;
    setState(() {
      loading = false;
      error = problem;
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.sports_mma, size: 64),
                const SizedBox(height: 8),
                const Text(
                  'Wrestling App',
                  style: TextStyle(fontSize: 28, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Text(isLogin ? 'Log in to your account' : 'Create an account'),
                const SizedBox(height: 24),
                TextField(
                  controller: emailController,
                  keyboardType: TextInputType.emailAddress,
                  decoration: const InputDecoration(
                    labelText: 'Email',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: passwordController,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'Password',
                    border: OutlineInputBorder(),
                  ),
                  onSubmitted: (_) => loading ? null : _submit(),
                ),
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      error!,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ),
                const SizedBox(height: 20),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: loading ? null : _submit,
                    child: loading
                        ? const SizedBox(
                            height: 20,
                            width: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(isLogin ? 'Log in' : 'Create account'),
                  ),
                ),
                TextButton(
                  onPressed: loading
                      ? null
                      : () => setState(() {
                          isLogin = !isLogin;
                          error = null;
                        }),
                  child: Text(
                    isLogin
                        ? 'Need an account? Sign up'
                        : 'Already have an account? Log in',
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// The home page of the application.
// It displays the welcome message and four big navigation buttons:
// the two on the left are green and the two on the right are red.
class HomePage extends StatelessWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context) {
    final WrestlingModel model = context.watch<WrestlingModel>();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Wrestling App'),
        centerTitle: true,
        actions: [
          IconButton(
            icon: const Icon(Icons.logout),
            tooltip: 'Log out',
            onPressed: () => _logout(context),
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            child: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Welcome back', style: TextStyle(fontSize: 16)),
                Text(
                  'Wrestling App',
                  style: TextStyle(fontSize: 28, fontWeight: FontWeight.bold),
                ),
              ],
            ),
          ),
          // The four big buttons fill the rest of the screen (2 rows of 2).
          Expanded(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              // The counts in the buttons come from the cloud, so they update live.
              child: StreamBuilder<List<Wrestler>>(
                stream: model.rosterStream,
                builder: (context, rosterSnap) {
                  return StreamBuilder<List<MatchResult>>(
                    stream: model.historyStream,
                    builder: (context, historySnap) {
                      final int wrestlerCount = rosterSnap.data?.length ?? 0;
                      final int matchCount = historySnap.data?.length ?? 0;

                      return Column(
                        children: [
                          Expanded(
                            child: Row(
                              children: [
                                Expanded(
                                  child: _bigTile(
                                    Icons.timer,
                                    'Scoreboard',
                                    '$matchCount matches',
                                    Colors.green.shade700,
                                    () =>
                                        _open(context, const ScoreboardPage()),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: _bigTile(
                                    Icons.groups,
                                    'Team Roster',
                                    '$wrestlerCount wrestlers',
                                    Colors.red.shade700,
                                    () => _open(context, const RosterPage()),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 12),
                          Expanded(
                            child: Row(
                              children: [
                                Expanded(
                                  child: _bigTile(
                                    Icons.accessibility_new,
                                    'Stance in Motion',
                                    'Drill timer',
                                    Colors.green.shade700,
                                    () => _open(
                                      context,
                                      const StanceInMotionPage(),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: _bigTile(
                                    Icons.bar_chart,
                                    'Stats',
                                    'Records and history',
                                    Colors.red.shade700,
                                    () => _open(context, const StatsPage()),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      );
                    },
                  );
                },
              ),
            ),
          ),
        ],
      ),
      bottomNavigationBar: _buildBottomBar(context),
    );
  }
}

// A big rectangle button for the home page.
Widget _bigTile(
  IconData icon,
  String title,
  String subtitle,
  Color color,
  VoidCallback onTap,
) {
  return Material(
    color: color,
    borderRadius: BorderRadius.circular(16),
    child: InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(12),
        // FittedBox shrinks the content a little on small screens
        // instead of overflowing.
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 56, color: Colors.white),
                const SizedBox(height: 12),
                Text(
                  title,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  style: const TextStyle(color: Colors.white70, fontSize: 14),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

// This widget represents a bottom navigation icon in the home page.
Widget _bottomIcon(
  IconData icon,
  String label,
  Color color, {
  VoidCallback? onTap,
}) {
  return GestureDetector(
    onTap: onTap,
    behavior: HitTestBehavior.opaque,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, color: color),
        const SizedBox(height: 4),
        Text(label, style: TextStyle(fontSize: 12, color: color)),
      ],
    ),
  );
}

// Opens a page. Used by the ribbon buttons below.
void _open(BuildContext context, Widget page) {
  Navigator.push(context, MaterialPageRoute(builder: (context) => page));
}

// Logs out. First close every page back to the first one, otherwise a page
// like Account would stay on screen on top of the login screen. Then sign
// out, and the auth gate shows the login page.
Future<void> _logout(BuildContext context) async {
  final NavigatorState navigator = Navigator.of(context);
  final WrestlingModel model = context.read<WrestlingModel>();
  navigator.popUntil((route) => route.isFirst);
  await model.signOut();
}

Widget _buildBottomBar(BuildContext context) {
  return Container(
    height: 70,
    color: Colors.black,
    child: Row(
      mainAxisAlignment: MainAxisAlignment.spaceAround,
      children: [
        // The green Trivia button opens the Trivia (API) screen.
        _bottomIcon(
          Icons.quiz,
          'Trivia',
          Colors.green,
          onTap: () {
            // Tell the model to start loading, then open the screen.
            context.read<WrestlingModel>().loadTrivia();
            Navigator.push(
              context,
              MaterialPageRoute(builder: (context) => const TriviaPage()),
            );
          },
        ),
        _bottomIcon(
          Icons.psychology,
          'AI Coach',
          Colors.green,
          onTap: () => _open(context, const AskCoachPage()),
        ),

        _bottomIcon(
          Icons.forum,
          'Forum',
          Colors.red,
          onTap: () => _open(context, const ForumPage()),
        ),
        _bottomIcon(
          Icons.settings,
          'Account',
          Colors.red,
          onTap: () => _open(context, const AccountPage()),
        ),
      ],
    ),
  );
}

// The scoreboard page of the application.
// It allows users to select wrestlers, run the 3-period clock, update scores, and finish matches.
class ScoreboardPage extends StatelessWidget {
  const ScoreboardPage({super.key});

  String _formatTime(int secondsLeft) {
    final int minutes = secondsLeft ~/ 60;
    final int seconds = secondsLeft % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  void _finishMatch(BuildContext context, List<Wrestler> roster) {
    final String? problem = context.read<WrestlingModel>().finishMatch(roster);
    if (problem != null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(problem)));
    } else {
      Navigator.pop(context);
    }
  }

  Widget _wrestlerPicker(
    String label,
    List<Wrestler> roster,
    String? selectedId,
    ValueChanged<String?> onChanged,
  ) {
    // Only use the saved pick if that wrestler is still in the roster.
    final bool exists = roster.any((w) => w.id == selectedId);

    return DropdownButton<String>(
      value: exists ? selectedId : null,
      isExpanded: true,
      hint: Text('$label wrestler'),
      items: roster
          .map(
            (w) => DropdownMenuItem<String>(
              value: w.id,
              child: Text('${w.name} (${w.weight})'),
            ),
          )
          .toList(),
      onChanged: onChanged,
    );
  }

  Widget _scorePanel(
    String label,
    Color color,
    int score,
    VoidCallback onPlus1,
    VoidCallback onPlus2,
    VoidCallback onPlus3,
    VoidCallback onPlus4,
  ) {
    return Container(
      padding: const EdgeInsets.all(12),
      color: color.withValues(alpha: 0.15),
      child: Column(
        children: [
          Text(
            label,
            style: TextStyle(fontWeight: FontWeight.bold, color: color),
          ),
          Text(
            '$score',
            style: const TextStyle(fontSize: 56, fontWeight: FontWeight.bold),
          ),
          Wrap(
            spacing: 6,
            children: [
              ElevatedButton(onPressed: onPlus1, child: const Text('+1')),
              ElevatedButton(onPressed: onPlus2, child: const Text('+2')),
              ElevatedButton(onPressed: onPlus3, child: const Text('+3')),
              ElevatedButton(onPressed: onPlus4, child: const Text('+4')),
            ],
          ),
        ],
      ),
    );
  }

  // Builds the main layout of the scoreboard page.
  // It includes the wrestler pickers, the period and clock, and the score panels.
  @override
  Widget build(BuildContext context) {
    final WrestlingModel model = context.watch<WrestlingModel>();

    // Tells the user which period they are in (or that the match is over).
    final bool matchOver = model.isLastPeriod && model.secondsLeft == 0;
    final String periodText = matchOver
        ? 'Time! Match over'
        : 'Period ${model.period} of ${model.totalPeriods}';

    return Scaffold(
      appBar: AppBar(title: const Text('Score Board / Clock')),
      body: StreamBuilder<List<Wrestler>>(
        stream: model.rosterStream,
        builder: (context, snapshot) {
          final List<Wrestler> roster = snapshot.data ?? const <Wrestler>[];
          final Wrestler? red = _findWrestler(roster, model.redId);
          final Wrestler? green = _findWrestler(roster, model.greenId);

          return Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: _wrestlerPicker(
                        'Red',
                        roster,
                        model.redId,
                        (id) => context.read<WrestlingModel>().selectRed(id),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _wrestlerPicker(
                        'Green',
                        roster,
                        model.greenId,
                        (id) => context.read<WrestlingModel>().selectGreen(id),
                      ),
                    ),
                  ],
                ),
                if (snapshot.hasData && roster.isEmpty)
                  const Padding(
                    padding: EdgeInsets.only(top: 4),
                    child: Text('Add wrestlers on the Team Roster page first.'),
                  ),
                const SizedBox(height: 12),
                Text(
                  periodText,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(
                  _formatTime(model.secondsLeft),
                  style: const TextStyle(
                    fontSize: 64,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    ElevatedButton(
                      onPressed: () =>
                          context.read<WrestlingModel>().toggleClock(),
                      child: Text(model.running ? 'Pause' : 'Start'),
                    ),
                    OutlinedButton(
                      // Disabled during the last period (there is no next one).
                      onPressed: model.isLastPeriod
                          ? null
                          : () => context.read<WrestlingModel>().nextPeriod(),
                      child: const Text('Next Period'),
                    ),
                    OutlinedButton(
                      onPressed: () =>
                          context.read<WrestlingModel>().resetMatch(),
                      child: const Text('Reset'),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: _scorePanel(
                        red?.name ?? 'Red',
                        Colors.red,
                        model.redScore,
                        () => context.read<WrestlingModel>().addRedPoints(1),
                        () => context.read<WrestlingModel>().addRedPoints(2),
                        () => context.read<WrestlingModel>().addRedPoints(3),
                        () => context.read<WrestlingModel>().addRedPoints(4),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _scorePanel(
                        green?.name ?? 'Green',
                        Colors.green,
                        model.greenScore,
                        () => context.read<WrestlingModel>().addGreenPoints(1),
                        () => context.read<WrestlingModel>().addGreenPoints(2),
                        () => context.read<WrestlingModel>().addGreenPoints(3),
                        () => context.read<WrestlingModel>().addGreenPoints(4),
                      ),
                    ),
                  ],
                ),
                const Spacer(),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: () => _finishMatch(context, roster),
                    child: const Text('Finish Match & Save Result'),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// The roster page. It shows this user's cloud roster (live).
class RosterPage extends StatelessWidget {
  const RosterPage({super.key});

  @override
  Widget build(BuildContext context) {
    final WrestlingModel model = context.watch<WrestlingModel>();

    return Scaffold(
      appBar: AppBar(title: const Text('Team Roster')),
      body: StreamBuilder<List<Wrestler>>(
        stream: model.rosterStream,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Text("Couldn't load the roster.\n${snapshot.error}"),
              ),
            );
          }
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }

          final List<Wrestler> roster = snapshot.data!;
          if (roster.isEmpty) {
            return const Center(
              child: Text('No wrestlers yet. Tap + to add one.'),
            );
          }

          return ListView.builder(
            itemCount: roster.length,
            itemBuilder: (context, index) {
              final Wrestler w = roster[index];
              final Uint8List? photo = w.photoBytes;
              return ListTile(
                leading: CircleAvatar(
                  backgroundImage: photo == null ? null : MemoryImage(photo),
                  child: photo == null ? Text('${w.weight}') : null,
                ),
                title: Text(w.name),
                subtitle: Text(
                  '${w.weight} lbs · Record: ${w.wins}-${w.losses}',
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  context.read<WrestlingModel>().selectWrestler(w.id);
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (context) => const WrestlerDetailPage(),
                    ),
                  );
                },
              );
            },
          );
        },
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () {
          Navigator.push(
            context,
            MaterialPageRoute(builder: (context) => const AddWrestlerPage()),
          );
        },
        child: const Icon(Icons.add),
      ),
    );
  }
}

// The add wrestler page of the application.
// It allows users to input a new wrestler's name and weight class, then save it to the cloud.
class AddWrestlerPage extends StatefulWidget {
  const AddWrestlerPage({super.key});

  @override
  State<AddWrestlerPage> createState() => _AddWrestlerPageState();
}

// The state of the add wrestler page.
// It manages the text field for the wrestler's name and the dropdown for selecting the weight class.
class _AddWrestlerPageState extends State<AddWrestlerPage> {
  final TextEditingController nameController = TextEditingController();
  final List<int> weightClasses = [
    125,
    133,
    141,
    149,
    157,
    165,
    174,
    184,
    197,
    285,
  ];
  int selectedWeight = 157;

  @override
  void dispose() {
    nameController.dispose();
    super.dispose();
  }

  void _save() {
    final String name = nameController.text.trim();
    if (name.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Please enter a name.')));
      return;
    }
    context.read<WrestlingModel>().addWrestler(name, selectedWeight);
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Add Wrestler')),
      body: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: nameController,
              decoration: const InputDecoration(
                labelText: 'Wrestler name',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 20),
            const Text('Weight class'),
            DropdownButton<int>(
              value: selectedWeight,
              isExpanded: true,
              items: weightClasses
                  // Map each weight class to a dropdown menu item.
                  .map(
                    (w) =>
                        DropdownMenuItem<int>(value: w, child: Text('$w lbs')),
                  )
                  .toList(),
              onChanged: (value) {
                if (value != null) {
                  setState(() => selectedWeight = value);
                }
              },
            ),
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              child: FilledButton(onPressed: _save, child: const Text('Save')),
            ),
          ],
        ),
      ),
    );
  }
}

// The wrestler detail page: photo (camera), record, and delete.
class WrestlerDetailPage extends StatelessWidget {
  const WrestlerDetailPage({super.key});

  Future<void> _takePhoto(BuildContext context, Wrestler wrestler) async {
    final String? problem = await context.read<WrestlingModel>().takePhoto(
      wrestler.id,
    );
    if (problem != null && context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(problem)));
    }
  }

  Future<void> _confirmDelete(BuildContext context, Wrestler wrestler) async {
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete wrestler?'),
        content: Text('${wrestler.name} will be removed from your roster.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (yes == true && context.mounted) {
      context.read<WrestlingModel>().deleteWrestler(wrestler.id);
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final WrestlingModel model = context.watch<WrestlingModel>();

    return StreamBuilder<List<Wrestler>>(
      stream: model.rosterStream,
      builder: (context, snapshot) {
        final Wrestler? wrestler = _findWrestler(
          snapshot.data ?? const <Wrestler>[],
          model.selectedWrestlerId,
        );

        if (wrestler == null) {
          return Scaffold(
            appBar: AppBar(title: const Text('Wrestler')),
            body: Center(
              child: snapshot.hasData
                  ? const Text('Wrestler not found')
                  : const CircularProgressIndicator(),
            ),
          );
        }

        final Uint8List? photo = wrestler.photoBytes;

        return Scaffold(
          appBar: AppBar(title: Text(wrestler.name)),
          body: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Center(
                child: CircleAvatar(
                  radius: 56,
                  backgroundImage: photo == null ? null : MemoryImage(photo),
                  child: photo == null
                      ? const Icon(Icons.person, size: 56)
                      : null,
                ),
              ),
              const SizedBox(height: 8),
              Center(
                child: TextButton.icon(
                  onPressed: () => _takePhoto(context, wrestler),
                  icon: const Icon(Icons.camera_alt),
                  label: Text(photo == null ? 'Take photo' : 'Retake photo'),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                wrestler.name,
                style: const TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 8),
              Text('Weight class: ${wrestler.weight} lbs'),
              const SizedBox(height: 24),
              Row(
                children: [
                  Expanded(
                    child: _statBox('Wins', wrestler.wins, Colors.green),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _statBox('Losses', wrestler.losses, Colors.red),
                  ),
                ],
              ),
              const SizedBox(height: 24),
              const SizedBox(height: 24),
              OutlinedButton.icon(
                onPressed: () => _confirmDelete(context, wrestler),
                icon: const Icon(Icons.delete_outline),
                label: const Text('Delete wrestler'),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _statBox(String label, int value, Color color) {
    return Container(
      padding: const EdgeInsets.all(16),
      color: color.withValues(alpha: 0.15),
      child: Column(
        children: [
          Text(
            '$value',
            style: const TextStyle(fontSize: 36, fontWeight: FontWeight.bold),
          ),
          Text(label),
        ],
      ),
    );
  }
}

// The stats page. Team records and match history come from the cloud (live).
class StatsPage extends StatelessWidget {
  const StatsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final WrestlingModel model = context.watch<WrestlingModel>();

    return Scaffold(
      appBar: AppBar(title: const Text('Stats')),
      body: ListView(
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 16, 16, 4),
            child: Text(
              'Team Records',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
          ),
          StreamBuilder<List<Wrestler>>(
            stream: model.rosterStream,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text("Couldn't load records.\n${snapshot.error}"),
                );
              }
              if (!snapshot.hasData) {
                return const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(child: CircularProgressIndicator()),
                );
              }

              final List<Wrestler> sorted = List<Wrestler>.from(snapshot.data!)
                ..sort((a, b) => b.wins.compareTo(a.wins));

              if (sorted.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text('No wrestlers yet. Add some on the roster page.'),
                );
              }

              return Column(
                children: [
                  for (final w in sorted)
                    ListTile(
                      title: Text(w.name),
                      subtitle: Text('${w.weight} lbs'),
                      trailing: Text(
                        '${w.wins}-${w.losses}',
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 24, 16, 4),
            child: Text(
              'Match History',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
          ),
          StreamBuilder<List<MatchResult>>(
            stream: model.historyStream,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text("Couldn't load history.\n${snapshot.error}"),
                );
              }
              if (!snapshot.hasData) {
                return const Padding(
                  padding: EdgeInsets.all(16),
                  child: Center(child: CircularProgressIndicator()),
                );
              }

              final List<MatchResult> history = snapshot.data!;
              if (history.isEmpty) {
                return const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text(
                    'No matches yet. Finish a match on the scoreboard.',
                  ),
                );
              }

              return Column(
                children: [
                  for (final m in history)
                    ListTile(
                      leading: const Icon(Icons.emoji_events),
                      title: Text('${m.winnerName} defeated ${m.loserName}'),
                      subtitle: Text(
                        '${m.redScore} - ${m.greenScore}  (${m.redName} vs ${m.greenName})',
                      ),
                    ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

// The "Ask the Coach" page. Type a wrestling question and the AI answers it.
// The answer lives in the model, so this page only needs a StatefulWidget
// for the text box.
class AskCoachPage extends StatefulWidget {
  const AskCoachPage({super.key});

  @override
  State<AskCoachPage> createState() => _AskCoachPageState();
}

class _AskCoachPageState extends State<AskCoachPage> {
  final TextEditingController controller = TextEditingController();

  // Example questions the user can tap.
  static const List<String> examples = [
    'Who is ranked number 1 in NCAA Division 1 wrestling?',
    'Who has the best career record in college wrestling?',
    'How many points is a takedown worth?',
  ];

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void _ask(String question) {
    FocusScope.of(context).unfocus();
    context.read<WrestlingModel>().askWrestlingQuestion(question);
  }

  @override
  Widget build(BuildContext context) {
    final WrestlingModel model = context.watch<WrestlingModel>();

    return Scaffold(
      appBar: AppBar(title: const Text('Ask the Coach')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: controller,
            textInputAction: TextInputAction.send,
            decoration: InputDecoration(
              labelText: 'Ask a wrestling question',
              border: const OutlineInputBorder(),
              suffixIcon: IconButton(
                icon: const Icon(Icons.send),
                tooltip: 'Ask',
                onPressed: model.askLoading
                    ? null
                    : () => _ask(controller.text),
              ),
            ),
            onSubmitted: model.askLoading ? null : _ask,
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final String example in examples)
                ActionChip(
                  label: Text(example),
                  onPressed: model.askLoading
                      ? null
                      : () {
                          controller.text = example;
                          _ask(example);
                        },
                ),
            ],
          ),
          const SizedBox(height: 20),
          if (model.askLoading) ...[
            const LinearProgressIndicator(),
            const SizedBox(height: 8),
            const Text('Looking that up...'),
          ],
          if (model.askError != null) ...[
            Text(
              model.askError!,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
            const SizedBox(height: 8),
            // Try again repeats the last question.
            OutlinedButton(
              onPressed: () => _ask(model.askQuestion),
              child: const Text('Try again'),
            ),
          ],
          if (model.askAnswer != null)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      model.askQuestion,
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 8),
                    Text(model.askAnswer!),
                    const SizedBox(height: 12),
                    const Text(
                      'AI answers can be wrong. Check the source it names.',
                      style: TextStyle(fontSize: 12),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// The trivia page of the application.
// It allows users to answer trivia questions and provides feedback on their answers.
class TriviaPage extends StatelessWidget {
  const TriviaPage({super.key});

  // Pull-to-refresh handler for the trivia page.
  // Refreshes the trivia questions from the model.
  Future<void> _refresh(BuildContext context) async {
    final WrestlingModel model = context.read<WrestlingModel>();
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);

    final bool ok = await model.refreshTrivia();
    if (!ok) {
      messenger.showSnackBar(
        const SnackBar(
          content: Text(
            "Couldn't get new questions. Try again in a few seconds.",
          ),
        ),
      );
    }
  }

  Widget _answerButton(
    BuildContext context,
    WrestlingModel model,
    int index,
    TriviaQuestion q,
    String answer,
  ) {
    final String? chosen = model.chosenAnswer(index);

    // Answer button for a trivia question.
    // It changes color based on whether the answer is correct or if it was the chosen answer.
    Color? color;
    if (chosen != null) {
      if (answer == q.correctAnswer) {
        color = Colors.green;
      } else if (answer == chosen) {
        color = Colors.red;
      }
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: SizedBox(
        width: double.infinity,
        child: OutlinedButton(
          onPressed: chosen == null
              ? () => context.read<WrestlingModel>().chooseAnswer(index, answer)
              : null,
          style: color == null
              ? null
              : OutlinedButton.styleFrom(
                  disabledBackgroundColor: color.withValues(alpha: 0.2),
                  disabledForegroundColor: Theme.of(context)
                      .colorScheme
                      .onSurface,
                ),
          child: Text(answer),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final WrestlingModel model = context.watch<WrestlingModel>();

    return Scaffold(
      appBar: AppBar(
        title: const Text('Trivia'),
        actions: [
          if (model.triviaStatus == TriviaStatus.data)
            Padding(
              padding: const EdgeInsets.only(right: 16),
              child: Center(
                child: Text(
                  'Score: ${model.triviaScore}/${model.trivia.length}',
                ),
              ),
            ),
        ],
      ),
      body: _buildBody(context, model),
    );
  }

  Widget _buildBody(BuildContext context, WrestlingModel model) {
    switch (model.triviaStatus) {
      // 1. Loading state for the trivia page.
      case TriviaStatus.loading:
        return const Center(child: CircularProgressIndicator());

      // 2. Error state for the trivia page.
      case TriviaStatus.error:
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.wifi_off, size: 56),
                const SizedBox(height: 12),
                const Text(
                  "Couldn't load trivia.\nCheck your internet connection.",
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
                FilledButton(
                  onPressed: () => context.read<WrestlingModel>().loadTrivia(),
                  child: const Text('Try again'),
                ),
              ],
            ),
          ),
        );

      // 3. Empty state for the trivia page (still pull-to-refresh, so the list must be scrollable).
      case TriviaStatus.empty:
        return RefreshIndicator(
          onRefresh: () => _refresh(context),
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            children: const [
              SizedBox(height: 160),
              Icon(Icons.help_outline, size: 56),
              SizedBox(height: 12),
              Center(child: Text('No questions found. Pull down to refresh.')),
            ],
          ),
        );

      // 4. Data state for the trivia page.
      case TriviaStatus.data:
        return RefreshIndicator(
          onRefresh: () => _refresh(context),
          child: ListView.builder(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(12),
            itemCount: model.trivia.length,
            itemBuilder: (context, index) {
              final TriviaQuestion q = model.trivia[index];
              return Card(
                margin: const EdgeInsets.only(bottom: 12),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${index + 1}. ${q.question}',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 8),
                      for (final answer in q.answers)
                        _answerButton(context, model, index, q, answer),
                    ],
                  ),
                ),
              );
            },
          ),
        );
    }
  }
}

// The stance in motion page of the application.
// It allows users to set a duration for a stance drill and provides a countdown timer.
class StanceInMotionPage extends StatelessWidget {
  const StanceInMotionPage({super.key});

  String _formatTime(int secondsLeft) {
    final int minutes = secondsLeft ~/ 60;
    final int seconds = secondsLeft % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final WrestlingModel model = context.watch<WrestlingModel>();
    final bool finished = model.stanceSecondsLeft == 0;

    return Scaffold(
      appBar: AppBar(title: const Text('Stance in Motion')),
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            const SizedBox(height: 12),
            Text(
              finished ? 'Time!' : 'Drill time',
              style: const TextStyle(fontSize: 20),
            ),
            Text(
              _formatTime(model.stanceSecondsLeft),
              style: const TextStyle(fontSize: 72, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 24),
            const Align(
              alignment: Alignment.centerLeft,
              child: Text('Set the time'),
            ),
            // Slider to set the duration of the stance drill.
            Slider(
              value: model.stanceDuration.toDouble(),
              min: WrestlingModel.stanceMinSeconds.toDouble(),
              max: WrestlingModel.stanceMaxSeconds.toDouble(),
              divisions: 39, // steps of 15 seconds: (600 - 15) / 15
              // The slider is disabled while the stance drill is running.
              label: _formatTime(model.stanceDuration),
              onChanged: model.stanceRunning
                  ? null
                  : (value) => context.read<WrestlingModel>().setStanceDuration(
                      value.round(),
                    ),
            ),
            const Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [Text('0:15'), Text('10:00')],
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                FilledButton(
                  onPressed: () =>
                      context.read<WrestlingModel>().toggleStance(),
                  child: Text(
                    model.stanceRunning
                        ? 'Pause'
                        : (finished ? 'Restart' : 'Start'),
                  ),
                ),
                const SizedBox(width: 12),
                OutlinedButton(
                  onPressed: () => context.read<WrestlingModel>().resetStance(),
                  child: const Text('Reset'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// Formats a post time like "11/12 8:09 PM".
String _forumTime(DateTime t) {
  final int hour12 = t.hour % 12 == 0 ? 12 : t.hour % 12;
  final String minute = t.minute.toString().padLeft(2, '0');
  final String ampm = t.hour >= 12 ? 'PM' : 'AM';
  return '${t.month}/${t.day} $hour12:$minute $ampm';
}

/// The forum page of the application.
/// Posts are stored in Firestore (collection "forum") and shared by all users.
class ForumPage extends StatefulWidget {
  const ForumPage({super.key});

  @override
  State<ForumPage> createState() => _ForumPageState();
}

class _ForumPageState extends State<ForumPage> {
  final TextEditingController controller = TextEditingController();

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void _send() {
    final String text = controller.text.trim();
    if (text.isEmpty) return;
    context.read<WrestlingModel>().postMessage(text);
    controller.clear();
  }

  @override
  Widget build(BuildContext context) {
    final WrestlingModel model = context.watch<WrestlingModel>();

    return Scaffold(
      appBar: AppBar(title: const Text('Forum')),
      body: Column(
        children: [
          Expanded(
            child: StreamBuilder<List<ForumPost>>(
              stream: model.forumStream,
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        "Couldn't load the forum.\n${snapshot.error}",
                      ),
                    ),
                  );
                }
                if (!snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }

                final List<ForumPost> posts = snapshot.data!;
                if (posts.isEmpty) {
                  return const Center(
                    child: Text('No posts yet. Start the conversation!'),
                  );
                }

                return ListView.builder(
                  itemCount: posts.length,
                  itemBuilder: (context, index) {
                    final ForumPost post = posts[index];
                    final bool mine = post.uid == model.uid;
                    return ListTile(
                      leading: CircleAvatar(
                        child: Text(
                          post.author.isEmpty
                              ? '?'
                              : post.author[0].toUpperCase(),
                        ),
                      ),
                      title: Text(post.text),
                      subtitle: Text(
                        '${post.author} · ${_forumTime(post.createdAt)}',
                      ),
                      // Only your own posts get a delete button.
                      trailing: mine
                          ? IconButton(
                              icon: const Icon(Icons.delete_outline),
                              tooltip: 'Delete post',
                              onPressed: () => context
                                  .read<WrestlingModel>()
                                  .deletePost(post.id),
                            )
                          : null,
                    );
                  },
                );
              },
            ),
          ),
          // The box at the bottom for writing a new post.
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: controller,
                      maxLength: 500,
                      textCapitalization: TextCapitalization.sentences,
                      decoration: const InputDecoration(
                        hintText: 'Write a post...',
                        border: OutlineInputBorder(),
                        counterText: '',
                      ),
                      onSubmitted: (_) => _send(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  IconButton.filled(
                    icon: const Icon(Icons.send),
                    tooltip: 'Post',
                    onPressed: _send,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The account settings page of the application.
/// It shows who is logged in and has the Log out button.
class AccountPage extends StatelessWidget {
  const AccountPage({super.key});

  @override
  Widget build(BuildContext context) {
    final WrestlingModel model = context.watch<WrestlingModel>();

    return Scaffold(
      appBar: AppBar(title: const Text('Account Settings')),
      body: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('Signed in as'),
            Text(
              model.email ?? 'Unknown',
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: () => _logout(context),
                icon: const Icon(Icons.logout),
                label: const Text('Log out'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
