import 'dart:convert';
import 'package:http/http.dart' as http;
import '../models/chat_message.dart';
import '../models/persona.dart';
import 'language_detector.dart';

/// Direct on-device Gemini API client using the user's own FREE Gemini API key.
/// Zero servers, zero tracking, zero payment.
class GeminiService {
  Future<String> ask({
    required String apiKey,
    required String model,
    required PersonaProfile persona,
    required String userText,
    required String languageMode,
    required List<ChatMessage> history,
    required List<String> memories,
    String? locationLabel,
  }) async {
    if (apiKey.trim().isEmpty) {
      return '${persona.userTitle}, please add your free Gemini API key in Settings (see How To Setup Guide) so I can answer open-ended AI questions. All local phone commands like calls, alarms, apps, weather, notes, and calendar already work offline!';
    }

    final detected = LanguageDetector.detect(userText, configuredMode: languageMode);
    final langInstr = LanguageDetector.promptInstructionFor(detected, languageMode);
    final memBlock = memories.isEmpty ? '' : '\nUser facts remembered locally:\n- ${memories.take(10).join('\n- ')}';
    final locBlock = (locationLabel != null && locationLabel.isNotEmpty) ? '\nUser city: $locationLabel.' : '';

    final systemPrompt = '${persona.systemPrompt}\n$langInstr$locBlock$memBlock\n'
        'Current local date/time: ${DateTime.now().toLocal()}. '
        'Never say "I didn\'t understand". Be helpful, natural, and concise for speech.';

    final contents = <Map<String, dynamic>>[];
    for (final m in history.take(10)) {
      if (m.role == 'system') continue;
      contents.add({
        'role': m.role == 'user' ? 'user' : 'model',
        'parts': [
          {'text': m.text}
        ],
      });
    }
    contents.add({
      'role': 'user',
      'parts': [
        {'text': userText}
      ],
    });

    final uri = Uri.parse(
      'https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent?key=${Uri.encodeComponent(apiKey.trim())}',
    );

    try {
      final resp = await http
          .post(
            uri,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'systemInstruction': {
                'parts': [
                  {'text': systemPrompt}
                ],
              },
              'contents': contents,
              'generationConfig': {
                'temperature': 0.7,
                'maxOutputTokens': 350,
              },
            }),
          )
          .timeout(const Duration(seconds: 25));

      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        final candidates = data['candidates'] as List?;
        if (candidates != null && candidates.isNotEmpty) {
          final parts = candidates[0]['content']?['parts'] as List?;
          if (parts != null && parts.isNotEmpty) {
            return parts.map((p) => p['text']?.toString() ?? '').join().trim();
          }
        }
        return '${persona.userTitle}, I received an empty response. Try asking again.';
      } else {
        final err = jsonDecode(resp.body);
        final msg = err['error']?['message']?.toString() ?? 'HTTP ${resp.statusCode}';
        return '${persona.userTitle}, Gemini API returned an error: $msg';
      }
    } catch (e) {
      return '${persona.userTitle}, I could not reach Gemini right now. Check your internet connection or API key.';
    }
  }
}
