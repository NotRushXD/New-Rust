import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:speech_to_text/speech_to_text.dart';
import '../models/alarm_item.dart';
import '../models/app_settings.dart';
import '../models/chat_message.dart';
import '../models/list_item.dart';
import '../models/note_item.dart';
import '../models/persona.dart';
import 'command_router.dart';
import 'database_service.dart';
import 'fuzzy_matcher.dart';
import 'gemini_service.dart';
import 'language_detector.dart';
import 'native_bridge_service.dart';

enum CoreState { idle, listening, thinking, speaking }

class AssistantController extends ChangeNotifier {
  final DatabaseService db = DatabaseService();
  final NativeBridgeService native = NativeBridgeService();
  final GeminiService gemini = GeminiService();
  late final CommandRouter router;

  final FlutterTts _tts = FlutterTts();
  final SpeechToText _stt = SpeechToText();

  AppSettings settings = const AppSettings();
  CoreState coreState = CoreState.idle;
  String liveTranscript = '';
  bool continuousListening = false;
  bool sttReady = false;
  bool ttsReady = false;
  bool isRecordingAudio = false;
  int memoryCount = 0;

  List<Map<String, String>> availableVoices = [];
  Map<String, dynamic> systemStatus = {};
  List<AlarmItem> activeAlarms = [];
  List<ChatMessage> messages = [];
  List<NoteItem> notes = [];
  List<ListEntry> listEntries = [];
  PendingEmailDraft? pendingEmail;

  // Callback so UI can open modals requested by voice commands
  void Function(String modalName)? onOpenModalRequest;

  StreamSubscription<Map<String, dynamic>>? _nativeEventSub;

  PersonaProfile get persona => PersonaProfile.fromId(settings.personaId);

  AssistantController() {
    router = CommandRouter(native: native, db: db);
  }

  Future<void> init() async {
    settings = await db.loadSettings();
    messages = await db.getChatMessages();
    activeAlarms = await db.getActiveAlarms();
    notes = await db.getNotes();
    listEntries = await db.getListEntries();
    memoryCount = (await db.getMemories()).length;

    await _initTts();
    await _initStt();
    await refreshSystemStatus();
    await _syncNativePrefs();

    _nativeEventSub = native.eventStream.listen(_handleNativeEvent);

    // Automatically request any missing Android runtime permissions on launch
    if (systemStatus['mic'] != true || systemStatus['ctrl'] != true) {
      await native.requestCorePermissions();
    }

    if (messages.isEmpty) {
      final greeting = settings.languageMode == 'hi' ? persona.greetingHi : persona.greetingEn;
      await _addMessage('assistant', greeting);
    }
    notifyListeners();
  }

  Future<void> _initTts() async {
    try {
      _tts.setStartHandler(() {
        coreState = CoreState.speaking;
        notifyListeners();
      });
      _tts.setCompletionHandler(() {
        coreState = CoreState.idle;
        notifyListeners();
        if (continuousListening) {
          Future.delayed(const Duration(milliseconds: 350), startListening);
        }
      });
      _tts.setErrorHandler((_) {
        coreState = CoreState.idle;
        notifyListeners();
      });

      dynamic rawVoices;
      try {
        rawVoices = await _tts.getVoices;
      } catch (_) {}
      if (rawVoices is List) {
        availableVoices = rawVoices
            .whereType<Map>()
            .map((v) => {
                  'name': (v['name'] ?? '').toString(),
                  'locale': (v['locale'] ?? '').toString(),
                })
            .where((v) => v['name']!.isNotEmpty)
            .toList()
          ..sort((a, b) => a['locale']!.compareTo(b['locale']!));
      }
      await _applyTtsConfig();
      ttsReady = true;
    } catch (_) {
      ttsReady = false;
    }
  }

  Future<void> _applyTtsConfig() async {
    try {
      await _tts.setLanguage(settings.speechAccent);
      await _tts.setPitch(settings.voicePitch);
      await _tts.setSpeechRate((settings.voiceSpeed * 0.5).clamp(0.25, 1.0));
      if (settings.voiceName.isNotEmpty) {
        await _tts.setVoice({'name': settings.voiceName, 'locale': settings.voiceLocale});
      }
    } catch (_) {}
  }

  Future<void> _initStt() async {
    try {
      sttReady = await _stt.initialize(
        onStatus: (status) {
          if (status == 'done' || status == 'notListening') {
            if (coreState == CoreState.listening) {
              coreState = CoreState.idle;
              notifyListeners();
              if (continuousListening) {
                Future.delayed(const Duration(milliseconds: 600), () {
                  if (continuousListening && coreState == CoreState.idle) startListening();
                });
              }
            }
          }
        },
        onError: (_) {
          if (coreState == CoreState.listening) {
            coreState = CoreState.idle;
            notifyListeners();
          }
        },
      );
    } catch (_) {
      sttReady = false;
    }
  }

  void _handleNativeEvent(Map<String, dynamic> ev) {
    final type = ev['type']?.toString() ?? '';
    final payload = ev['payload']?.toString() ?? '';
    if (type == 'wake_triggered') {
      if (payload.isNotEmpty) {
        handleUserInput(payload);
      } else {
        speak(settings.languageMode == 'hi' ? 'Haan ${persona.userTitle}?' : 'Yes, ${persona.userTitle}?');
        Future.delayed(const Duration(milliseconds: 900), startListening);
      }
    } else if (type == 'briefing_opened' && payload.isNotEmpty) {
      _addMessage('assistant', payload);
      speak(payload);
    } else if (type == 'permissions_updated') {
      refreshSystemStatus();
      _initStt();
    } else if (type == 'gmail_opened') {
      onOpenModalRequest?.call('mail');
    } else if (type == 'call_alert') {
      try {
        final data = jsonDecode(payload) as Map<String, dynamic>;
        final msg = data['message']?.toString() ?? 'Call alert: ${data['who']}';
        _addMessage('system', msg);
        speak(msg);
      } catch (_) {}
    }
  }

  Future<void> refreshSystemStatus() async {
    systemStatus = await native.getSystemStatus();
    activeAlarms = await db.getActiveAlarms();
    notifyListeners();
  }

  Future<void> _syncNativePrefs() async {
    await native.setPersonaTtsPrefs(
      personaName: persona.name,
      userTitle: persona.userTitle,
      pitch: settings.voicePitch,
      rate: settings.voiceSpeed,
      lang: settings.speechAccent,
    );
    await native.setWakePersona(persona: persona.name, lang: settings.speechAccent);
  }

  /* ---------------- Voice Listening & Speaking ---------------- */

  Future<void> toggleCoreListening() async {
    if (coreState == CoreState.speaking) {
      await _tts.stop();
      coreState = CoreState.idle;
      notifyListeners();
      return;
    }
    if (coreState == CoreState.listening) {
      continuousListening = false;
      await _stt.stop();
      coreState = CoreState.idle;
      notifyListeners();
      return;
    }
    await startListening();
  }

  Future<void> startListening() async {
    if (!sttReady) {
      await _initStt();
    }
    if (!sttReady) {
      await native.requestCorePermissions();
      return;
    }
    await _tts.stop();
    liveTranscript = '';
    coreState = CoreState.listening;
    notifyListeners();

    await _stt.listen(
      localeId: settings.speechAccent.replaceAll('-', '_'),
      listenFor: Duration(seconds: settings.wakeWindowSeconds + 10),
      pauseFor: const Duration(seconds: 3),
      onResult: (res) {
        liveTranscript = res.recognizedWords;
        notifyListeners();
        if (res.finalResult && res.recognizedWords.trim().isNotEmpty) {
          final spoken = res.recognizedWords.trim();
          liveTranscript = '';
          handleUserInput(spoken);
        }
      },
    );
  }

  Future<void> speak(String text) async {
    if (text.trim().isEmpty) return;
    await _applyTtsConfig();
    await _tts.speak(text);
  }

  /* ---------------- Locked-Screen Safety ---------------- */

  static final RegExp _lockSafeRe = RegExp(
      r'\b(turn off|stop|dismiss)\b.*\balarm|\b(remind me|set (an? )?alarm|alarm laga|yaad dila|set (a )?timer|timer laga|active reminders|my reminders|list alarms|show alarms|what alarms)\b');
  static final RegExp _lockPrivateRe = RegExp(
      r'\b(call|dial|ring|redial|open|launch|email|e-mail|mail|gmail|inbox|whatsapp|text|sms|message|calendar|event|events|schedule|delete|remove|cancel|record|recording|note|remember|list|missed|miscall|miscalls|logs|history|send|play|search|memory)\b');

  /// True when this request must wait until the phone is unlocked.
  Future<bool> _blockedWhileLocked(String text) async {
    if (!settings.lockedSafetyEnabled) return false;
    final lower = text.toLowerCase();
    if (_lockSafeRe.hasMatch(lower)) return false;
    final looksPrivate = _lockPrivateRe.hasMatch(lower) ||
        (lower.trim().split(RegExp(r'\s+')).length == 1 && lower.trim().length >= 3 && !_lockSingleSafe.contains(lower.trim()));
    if (!looksPrivate) return false;
    return native.isDeviceLocked();
  }

  static const Set<String> _lockSingleSafe = {
    'hello', 'hi', 'hey', 'thanks', 'thank', 'bye', 'okay', 'ok', 'good', 'morning', 'night',
    'weather', 'time', 'date', 'joke', 'mausam', 'battery', 'flashlight', 'torch',
  };

  Future<void> _lockedReply() async {
    final reply = settings.languageMode == 'hi'
        ? '${persona.userTitle}, phone locked hai. Yeh kaam karne ke liye pehle unlock kijiye.'
        : 'The phone is locked, ${persona.userTitle}. Please unlock it first so I can do that.';
    await _addMessage('assistant', reply);
    coreState = CoreState.idle;
    notifyListeners();
    await speak(reply);
  }

  /* ---------------- Main Input Processing (Fuzzy + Confirm + Local + Gemini) ---------------- */

  Future<void> handleUserInput(String rawInput) async {
    final trimmed = rawInput.trim();
    if (trimmed.isEmpty) return;

    await _addMessage('user', trimmed);
    coreState = CoreState.thinking;
    notifyListeners();

    // 0. Locked-Screen Safety: private actions wait until the phone is unlocked
    if (await _blockedWhileLocked(trimmed)) {
      await _lockedReply();
      return;
    }

    // 1. Handle Pending Email Confirmation FIRST (Never send without explicit YES)
    if (pendingEmail != null) {
      final lower = trimmed.toLowerCase();
      if (RegExp(r'^(yes|haan|han|send|confirm|ok|okay|sure|do it)\b').hasMatch(lower)) {
        await confirmPendingEmail();
        return;
      } else if (RegExp(r'^(no|nahi|cancel|stop|drop|abort)\b').hasMatch(lower)) {
        cancelPendingEmail();
        return;
      }
    }

    // 2. Fuzzy Persona / Wake Word Matching (NEVER say "I didn't understand")
    String effectiveInput = trimmed;
    final fuzzyMatch = FuzzyMatcher.matchPersonaWake(trimmed, persona);
    if (fuzzyMatch != null && fuzzyMatch.isWakeCall) {
      if (fuzzyMatch.persona.id != persona.id && fuzzyMatch.confidence >= 0.85) {
        await switchPersona(fuzzyMatch.persona.id);
      }
      if (fuzzyMatch.strippedCommand.isEmpty) {
        // User just called the assistant's name (or mispronounced it like "Hey Rusht" / "Hey Litty")
        final ack = settings.languageMode == 'hi'
            ? 'Ji ${persona.userTitle}, main sun raha hoon. Boliye!'
            : 'Yes ${persona.userTitle}, I am listening. How can I help?';
        await _addMessage('assistant', ack);
        coreState = CoreState.idle;
        notifyListeners();
        await speak(ack);
        return;
      }
      effectiveInput = fuzzyMatch.strippedCommand;
    }

    // 3. Try Local & Native Command Router
    final localRes = await router.route(effectiveInput, persona: persona, settings: settings);
    if (localRes.handled) {
      if (localRes.switchPersona != null) {
        await switchPersona(localRes.switchPersona!);
      }
      if (localRes.pendingEmail != null) {
        pendingEmail = localRes.pendingEmail;
      }
      if (localRes.openModal != null) {
        onOpenModalRequest?.call(localRes.openModal!);
      }
      activeAlarms = await db.getActiveAlarms();
      notes = await db.getNotes();
      listEntries = await db.getListEntries();
      memoryCount = (await db.getMemories()).length;
      await _addMessage('assistant', localRes.reply);
      coreState = CoreState.idle;
      notifyListeners();
      await speak(localRes.reply);
      return;
    }

    // 4. Special single-word contact shortcut (e.g., user says "Rush" -> fuzzy call check if 1-2 words & not a greeting)
    if (effectiveInput.split(RegExp(r'\s+')).length == 1 && effectiveInput.length >= 3) {
      final lower = effectiveInput.toLowerCase();
      const nonNames = {'hello', 'hi', 'hey', 'thanks', 'thank', 'bye', 'okay', 'ok', 'good', 'morning', 'night'};
      if (!nonNames.contains(lower)) {
        final callTry = await native.callContact(effectiveInput);
        if (callTry['ok'] == true) {
          final who = callTry['name']?.toString() ?? effectiveInput;
          final suffix = persona.id == PersonaId.rio ? 'friend' : persona.userTitle;
          final reply = 'Calling $who now, $suffix.';
          await _addMessage('assistant', reply);
          coreState = CoreState.idle;
          notifyListeners();
          await speak(reply);
          return;
        }
      }
    }

    // 5. Fallback to On-Device Direct Gemini API
    final locked = settings.lockedSafetyEnabled && await native.isDeviceLocked();
    final memories = locked ? <String>[] : await db.getMemories();
    final reply = await gemini.ask(
      apiKey: settings.geminiApiKey,
      model: settings.geminiModel,
      persona: persona,
      userText: effectiveInput,
      languageMode: settings.languageMode,
      history: messages,
      memories: memories,
      locationLabel: settings.lastCity,
    );
    await _addMessage('assistant', reply);
    coreState = CoreState.idle;
    notifyListeners();
    await speak(reply);
  }

  Future<void> confirmPendingEmail() async {
    final draft = pendingEmail;
    if (draft == null) return;
    if (settings.lockedSafetyEnabled && await native.isDeviceLocked()) {
      await _lockedReply();
      return;
    }
    pendingEmail = null;
    notifyListeners();

    final res = draft.replyAlertId != null
        ? await native.gmailSendReply(alertId: draft.replyAlertId!, body: draft.body, confirmed: true)
        : await native.gmailSendNew(to: draft.to, subject: draft.subject, body: draft.body, confirmed: true);

    final reply = res['ok'] == true
        ? 'Email sent to ${draft.to}, ${persona.userTitle}.'
        : 'Could not send email: ${res['error'] ?? 'Check Gmail connection'}';
    await _addMessage('assistant', reply);
    coreState = CoreState.idle;
    notifyListeners();
    await speak(reply);
  }

  void cancelPendingEmail() {
    pendingEmail = null;
    final reply = 'Okay ${persona.userTitle}, I cancelled that email draft. What would you like to say instead?';
    _addMessage('assistant', reply);
    coreState = CoreState.idle;
    notifyListeners();
    speak(reply);
  }

  /* ---------------- Persona & Settings Updates ---------------- */

  Future<void> switchPersona(PersonaId id) async {
    final next = PersonaProfile.all.firstWhere((p) => p.id == id);
    settings = settings.copyWith(
      personaId: id.name,
      voicePitch: next.defaultPitch,
      voiceSpeed: next.defaultSpeed,
    );
    await db.saveSettings(settings);
    await _applyTtsConfig();
    await _syncNativePrefs();
    notifyListeners();
  }

  Future<void> updateSettings(AppSettings next) async {
    settings = next;
    await db.saveSettings(settings);
    await _applyTtsConfig();
    await _syncNativePrefs();
    await native.setBackgroundServiceEnabled(settings.bgModeEnabled);
    await native.setWakeWordEnabled(
      settings.wakeWordEnabled,
      persona: persona.name,
      lang: settings.speechAccent,
    );
    await native.configureBriefing(
      briefing: settings.dailyBriefingEnabled,
      alerts: settings.weatherAlertsEnabled,
      lat: settings.lastLat,
      lon: settings.lastLon,
      label: settings.lastCity,
    );
    await refreshSystemStatus();
  }

  Future<String> syncLocation() async {
    final loc = await native.getCurrentLocation();
    if (loc['ok'] == true) {
      settings = settings.copyWith(
        lastCity: loc['city']?.toString() ?? '',
        lastLat: (loc['lat'] as num?)?.toDouble(),
        lastLon: (loc['lon'] as num?)?.toDouble(),
      );
      await db.saveSettings(settings);
      await refreshSystemStatus();
      return 'Location synced: ${settings.lastCity}';
    }
    return loc['error']?.toString() ?? 'Could not sync location';
  }

  Future<void> addAlarmManual(String title, DateTime when, {String kind = 'Alarm'}) async {
    final id = DateTime.now().millisecondsSinceEpoch % 10000000;
    final item = AlarmItem(id: id, title: title, kind: kind, triggerAtMs: when.millisecondsSinceEpoch);
    await db.upsertAlarm(item);
    await native.scheduleAlarm(id: id, atMs: when.millisecondsSinceEpoch, title: title, kind: kind);
    activeAlarms = await db.getActiveAlarms();
    notifyListeners();
  }

  Future<void> deleteAlarm(int id) async {
    await native.cancelAlarm(id);
    await db.deleteAlarm(id);
    activeAlarms = await db.getActiveAlarms();
    notifyListeners();
  }

  Future<void> clearChat() async {
    await db.clearChatHistory();
    messages = [];
    notifyListeners();
  }

  Future<String> exportBackup() async {
    final json = await db.exportBackupJson();
    final dir = await getTemporaryDirectory();
    final file = File('${dir.path}/rust_ai_backup_${DateTime.now().millisecondsSinceEpoch}.json');
    await file.writeAsString(json);
    await Share.shareXFiles([XFile(file.path)], text: 'Rust – Ai Assistant Local Backup');
    return 'Backup exported successfully.';
  }

  Future<String> importBackup() async {
    final picked = await FilePicker.platform.pickFiles(type: FileType.custom, allowedExtensions: ['json']);
    if (picked == null || picked.files.single.path == null) return 'Import cancelled.';
    final raw = await File(picked.files.single.path!).readAsString();
    settings = await db.importBackupJson(raw);
    messages = await db.getChatMessages();
    activeAlarms = await db.getActiveAlarms();
    for (final a in activeAlarms) {
      await native.scheduleAlarm(id: a.id, atMs: a.triggerAtMs, title: a.title, kind: a.kind);
    }
    notes = await db.getNotes();
    listEntries = await db.getListEntries();
    memoryCount = (await db.getMemories()).length;
    await updateSettings(settings);
    notes = await db.getNotes();
    notifyListeners();
    return 'Backup imported and restored!';
  }

  Future<void> _addMessage(String role, String text) async {
    final msg = ChatMessage(
      role: role,
      text: text,
      personaName: persona.name,
      timestampMs: DateTime.now().millisecondsSinceEpoch,
    );
    messages = [...messages, msg];
    await db.insertChatMessage(msg);
  }

  @override
  void dispose() {
    _nativeEventSub?.cancel();
    _tts.stop();
    _stt.stop();
    super.dispose();
  }
}
