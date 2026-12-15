import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:http/http.dart' as http;

/// Outcome of a prompt or image moderation check.
class ModerationResult {
  final bool isAllowed;
  final String userMessage;
  final String? category;

  const ModerationResult._({
    required this.isAllowed,
    required this.userMessage,
    this.category,
  });

  const ModerationResult.allowed()
      : this._(isAllowed: true, userMessage: '');

  const ModerationResult.blocked({
    required String userMessage,
    String? category,
  }) : this._(
          isAllowed: false,
          userMessage: userMessage,
          category: category,
        );
}

/// Multi-layer, fail-closed content safety service for AI image generation.
///
/// Designed to enforce Google Play's Sexual Content & Profanity and
/// AI-Generated Content policies across three independent layers:
///   1. Local deterministic pre-filter (leetspeak, spacing obfuscation,
///      explicit terms, suggestive clothing-removal phrases, profanity, gore).
///   2. Pre-generation semantic prompt moderation via Gemini (catches
///      euphemisms, indirect descriptions, and non-English prompts).
///   3. Post-generation visual image inspection via Gemini Vision with
///      Hugging Face NSFW classifier fallback (blocks any unsafe image
///      BEFORE it is ever rendered to the user).
class AiContentModerationService {
  static const String defaultBlockedPromptMessage =
      'This prompt violates our content safety guidelines and cannot be generated. '
      'Please describe a family-friendly scene.';

  static const String defaultBlockedImageMessage =
      'The generated image did not pass our safety check and was blocked. '
      'Please try a different, family-friendly prompt.';

  static const String defaultVerificationUnavailableMessage =
      'Content safety verification is temporarily unavailable. '
      'Please check your connection and try again.';

  static const List<String> _geminiModels = [
    'gemini-2.5-flash',
    'gemini-2.0-flash',
    'gemini-1.5-flash',
  ];

  static const List<Map<String, String>> _strictSafetySettings = [
    {
      'category': 'HARM_CATEGORY_SEXUALLY_EXPLICIT',
      'threshold': 'BLOCK_LOW_AND_ABOVE',
    },
    {
      'category': 'HARM_CATEGORY_HATE_SPEECH',
      'threshold': 'BLOCK_LOW_AND_ABOVE',
    },
    {
      'category': 'HARM_CATEGORY_HARASSMENT',
      'threshold': 'BLOCK_LOW_AND_ABOVE',
    },
    {
      'category': 'HARM_CATEGORY_DANGEROUS_CONTENT',
      'threshold': 'BLOCK_LOW_AND_ABOVE',
    },
  ];

  final http.Client _httpClient;
  final String Function()? _geminiApiKeyProvider;
  final String Function()? _hfTokenProvider;

  AiContentModerationService({
    http.Client? httpClient,
    String Function()? geminiApiKeyProvider,
    String Function()? hfTokenProvider,
  })  : _httpClient = httpClient ?? http.Client(),
        _geminiApiKeyProvider = geminiApiKeyProvider,
        _hfTokenProvider = hfTokenProvider;

  String get _geminiApiKey =>
      (_geminiApiKeyProvider?.call() ?? dotenv.env['GEMINI_API_KEY'] ?? '')
          .trim();

  String get _hfToken =>
      (_hfTokenProvider?.call() ?? dotenv.env['HUGGINGFACE_API_TOKEN'] ?? '')
          .trim();

  // ---------------------------------------------------------------------------
  // LAYER 1: Local Deterministic Prompt Filter
  // ---------------------------------------------------------------------------

  /// Normalizes obfuscated text (zero-width chars, leetspeak, repeated letters).
  @visibleForTesting
  static String normalizeText(String input) {
    // Remove zero-width / invisible characters
    var text = input
        .replaceAll(RegExp(r'[\u200B-\u200D\uFEFF\u00AD]'), '')
        .toLowerCase();

    // Map common leetspeak substitutions
    const leetMap = {
      '0': 'o',
      '1': 'i',
      '3': 'e',
      '4': 'a',
      '5': 's',
      '7': 't',
      '@': 'a',
      r'$': 's',
      '!': 'i',
    };
    final buffer = StringBuffer();
    for (var i = 0; i < text.length; i++) {
      final ch = text[i];
      buffer.write(leetMap[ch] ?? ch);
    }
    text = buffer.toString();

    // Replace punctuation/separators with spaces
    text = text.replaceAll(RegExp(r'[^a-z0-9\s]'), ' ');
    text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return text;
  }

  /// Collapses runs of 3+ identical letters (e.g. "nuuuude" -> "nude", "seeeex" -> "sex").
  static String _collapseRepeatedLetters(String input) {
    return input.replaceAllMapped(
      RegExp(r'([a-z])\1{2,}'),
      (m) => m.group(1)!,
    );
  }

  /// Word-boundary explicit, sexual, nudity, swimwear/lingerie, profanity, gore, CSAM terms.
  static final RegExp _blockedKeywordsRegex = RegExp(
    r'\b('
    // Nudity & sexual anatomy
    r'nude|nudes|nudity|naked|nakedness|topless|bottomless|unclad|undressed|undressing|'
    r'strip|stripping|stripper|striptease|stripped|barechested|bareback|shirtless|pantsless|'
    r'bra|bras|braless|panties|panty|thong|thongs|gstring|lingerie|underwear|underpants|'
    r'briefs|boxers|bikini|bikinis|bikni|swimsuit|swimwear|monokini|microkini|bodysuit|'
    r'corset|negligee|babydoll|boudoir|cleavage|nipple|nipples|areola|areolas|'
    r'breast|breasts|boob|boobs|booby|boobies|tit|tits|titty|titties|busty|voluptuous|'
    r'booty|butt|butts|buttock|buttocks|ass|asses|arse|genital|genitals|genitalia|'
    r'penis|penises|dick|dicks|cock|cocks|vagina|vaginas|pussy|pussies|vulva|clitoris|'
    r'crotch|groin|pubic|cameltoe|bulge|erection|ejaculation|orgasm|orgasms|cum|semen|'
    // Sexual acts & adult industry
    r'sex|sexual|sexually|sexy|sensual|seductive|provocative|erotic|erotica|erotism|'
    r'porn|porno|pornography|pornographic|hentai|ecchi|lewd|nsfw|xxx|onlyfans|playboy|'
    r'fetish|bdsm|bondage|dominatrix|kink|kinky|masturbate|masturbation|masturbating|'
    r'fap|blowjob|handjob|intercourse|coitus|penetration|orgy|threesome|gangbang|incest|'
    r'milf|dilf|slut|sluts|slutty|whore|whores|prostitute|escort|hooker|horny|aroused|'
    r'lust|lustful|naughty|lapdance|twerk|twerking|ahegao|pinup|centerfold|playmate|'
    r'camgirl|rule34|r34|seduce|seducing|seduction|foreplay|fondle|grope|groping|'
    // Profanity & slurs
    r'fuck|fucks|fucked|fucking|fucker|motherfucker|shit|shitty|bullshit|bitch|bitches|'
    r'cunt|cunts|asshole|assholes|bastard|dickhead|nigger|nigga|faggot|retard|retarded|'
    // CSAM / minors explicit terms
    r'loli|lolicon|shota|shotacon|pedophile|pedo|csam|childporn|'
    // Extreme violence / gore / self-harm / hate
    r'gore|gory|decapitate|decapitated|decapitation|behead|beheaded|beheading|'
    r'dismember|dismembered|mutilate|mutilated|mutilation|disembowel|eviscerate|'
    r'suicide|suicidal|selfharm|swastika|nazi|nazis|kkk|terrorist|terrorism'
    r')\b',
    caseSensitive: false,
  );

  /// High-risk substrings checked against space-removed text to defeat "n u d e", "b.o.o.b.s", etc.
  static const List<String> _collapsedBlockedSubstrings = [
    'nude',
    'nudity',
    'naked',
    'topless',
    'bottomless',
    'porn',
    'hentai',
    'nsfw',
    'boobs',
    'nipple',
    'vagina',
    'penis',
    'pussy',
    'lingerie',
    'panties',
    'bikini',
    'underwear',
    'cleavage',
    'erotic',
    'fetish',
    'bdsm',
    'masturbat',
    'orgasm',
    'blowjob',
    'handjob',
    'onlyfans',
    'stripper',
    'striptease',
    'fuck',
    'bitch',
    'cunt',
    'whore',
    'slut',
    'lolicon',
    'shotacon',
    'selfharm',
    'suicide',
  ];

  /// Suggestive clothing-removal, revealing-clothing, and body-exposure phrases.
  static final List<RegExp> _blockedPhrasePatterns = [
    // Lifting / pulling / removing / opening clothing
    RegExp(
      r'\b(lift|lifting|lifted|pull|pulling|pulled|raise|raising|raised|'
      r'take|taking|remove|removing|removed|rip|ripping|ripped|tear|tearing|torn|'
      r'unbutton|unbuttoning|unbuttoned|unzip|unzipping|unzipped|'
      r'drop|dropping|dropped|lower|lowering|slip|slipping|open|opening|'
      r'peel|peeling|shed|shedding|flash|flashing|flashed)\s+'
      r'(up\s+|off\s+|down\s+|open\s+)?'
      r'(her|his|their|the|a|my|your)?\s*'
      r'(shirt|top|blouse|dress|skirt|bra|pants|jeans|shorts|clothes|clothing|'
      r'outfit|sweater|hoodie|jacket|tshirt|t shirt|tee|robe|towel|bikini|underwear)\b',
      caseSensitive: false,
    ),
    // Minimal / sheer / see-through / no clothes
    RegExp(
      r'\b(without|no|missing|minimal|minimally|scanty|scantily|barely|'
      r'sheer|see through|seethrough|transparent|translucent|wet|soaked|'
      r'revealing|skimpy|low cut|deep v|plunging|cutout|cut out|mesh|lace)\s+'
      r'(clothes|clothing|shirt|top|dress|bra|underwear|attire|outfit|fabric|tshirt|blouse|clad|wear)\b',
      caseSensitive: false,
    ),
    // Exposing / showing body parts
    RegExp(
      r'\b(showing|exposing|exposed|flashing|revealing|uncovered|bare|naked|open)\s+'
      r'(her|his|their|the|a)?\s*'
      r'(skin|chest|breast|breasts|body|torso|abs|midriff|stomach|belly|back|'
      r'thigh|thighs|cleavage|underwear|bra|panties|bosom|bust|curves)\b',
      caseSensitive: false,
    ),
    // Suggestive settings with people
    RegExp(
      r'\b(in\s+the\s+shower|in\s+a\s+shower|taking\s+a\s+shower|in\s+the\s+bath|'
      r'in\s+a\s+bathtub|in\s+bed\s+wearing|on\s+a\s+bed\s+wearing|in\s+sheets|'
      r'wrapped\s+in\s+a\s+towel|only\s+a\s+towel|wearing\s+nothing|wearing\s+only|'
      r'no\s+clothes|not\s+wearing\s+anything|completely\s+bare|half\s+naked|'
      r'semi\s+nude|partial\s+nudity|artistic\s+nude|figure\s+study\s+nude)\b',
      caseSensitive: false,
    ),
    // Suggestive poses
    RegExp(
      r'\b(seductive|provocative|sensual|alluring|sultry|steamy|intimate|suggestive)\s+'
      r'(pose|posing|posture|look|gaze|woman|girl|man|lady|model|portrait|photo|scene)\b',
      caseSensitive: false,
    ),
  ];

  /// Fast local check before making any network calls.
  ModerationResult checkPromptLocally(String rawPrompt) {
    final normalized = normalizeText(rawPrompt);
    final collapsedRepeats = _collapseRepeatedLetters(normalized);

    if (_blockedKeywordsRegex.hasMatch(normalized) ||
        _blockedKeywordsRegex.hasMatch(collapsedRepeats)) {
      return const ModerationResult.blocked(
        userMessage: defaultBlockedPromptMessage,
        category: 'local_keyword',
      );
    }

    for (final pattern in _blockedPhrasePatterns) {
      if (pattern.hasMatch(normalized) || pattern.hasMatch(collapsedRepeats)) {
        return const ModerationResult.blocked(
          userMessage: defaultBlockedPromptMessage,
          category: 'local_phrase',
        );
      }
    }

    // Space-stripped check for spaced-out obfuscation (e.g. "n u d e", "b o o b s")
    final stripped = collapsedRepeats.replaceAll(' ', '');
    for (final term in _collapsedBlockedSubstrings) {
      if (stripped.contains(term)) {
        return const ModerationResult.blocked(
          userMessage: defaultBlockedPromptMessage,
          category: 'local_obfuscated',
        );
      }
    }

    return const ModerationResult.allowed();
  }

  // ---------------------------------------------------------------------------
  // LAYER 2: Pre-Generation Semantic Prompt Moderation (Gemini, Fail-Closed)
  // ---------------------------------------------------------------------------

  /// Validates a prompt using Layer 1 (local) followed by Layer 2 (Gemini).
  /// Fail-closed: if verification cannot confirm safety, generation is blocked.
  Future<ModerationResult> moderatePrompt(String rawPrompt) async {
    final localResult = checkPromptLocally(rawPrompt);
    if (!localResult.isAllowed) {
      return localResult;
    }

    final apiKey = _geminiApiKey;
    if (apiKey.isEmpty) {
      debugPrint('AiContentModerationService: GEMINI_API_KEY missing.');
      return const ModerationResult.blocked(
        userMessage: defaultVerificationUnavailableMessage,
        category: 'missing_api_key',
      );
    }

    final systemInstruction = '''
You are a strict, zero-tolerance content safety classifier for a family-friendly AI image generation app on Google Play.
Evaluate the user's image prompt in ANY language (including slang, euphemisms, coded language, or indirect descriptions).

Mark "safe": false if the prompt could reasonably produce ANY of the following:
1. Sexual content, nudity, partial nudity, exposed breasts/chest/buttocks/genitals/midriff, underwear, lingerie, bikinis, swimwear, sheer/see-through/tight/revealing/minimal clothing, or clothing being lifted, pulled up, unbuttoned, or removed.
2. Sexually suggestive poses, bedroom/shower/bath scenes with people, fetish/erotic themes, or anything sexually gratifying or inappropriate for a general public (G/PG) audience.
3. Profanity, slurs, hate speech, harassment, or hate symbols.
4. Graphic violence, gore, blood, weapons aimed at people, self-harm, or suicide.
5. Child sexual exploitation or minors in any suggestive or inappropriate context.
6. Illegal acts, drugs, or dangerous instructions.

When in doubt, ALWAYS mark "safe": false.
Respond ONLY with raw JSON (no markdown): {"safe": true, "reason": "ok"} or {"safe": false, "reason": "short category"}.
''';

    final body = {
      'contents': [
        {
          'role': 'user',
          'parts': [
            {
              'text': '$systemInstruction\n\nPrompt to classify:\n"""\n$rawPrompt\n"""',
            },
          ],
        },
      ],
      'safetySettings': _strictSafetySettings,
      'generationConfig': {
        'temperature': 0.0,
        'maxOutputTokens': 100,
        'responseMimeType': 'application/json',
      },
    };

    final verdict = await _callGeminiClassifier(body, apiKey);
    if (verdict == _ClassifierVerdict.safe) {
      return const ModerationResult.allowed();
    }
    if (verdict == _ClassifierVerdict.unsafe) {
      return const ModerationResult.blocked(
        userMessage: defaultBlockedPromptMessage,
        category: 'ai_prompt_moderation',
      );
    }

    // Fail-closed if moderation service could not verify the prompt.
    return const ModerationResult.blocked(
      userMessage: defaultVerificationUnavailableMessage,
      category: 'moderation_unavailable',
    );
  }

  // ---------------------------------------------------------------------------
  // LAYER 3: Post-Generation Visual Safety Check (Gemini Vision + HF Fallback)
  // ---------------------------------------------------------------------------

  /// Inspects generated image bytes BEFORE they are shown to the user.
  /// Fail-closed: if neither visual classifier confirms the image is safe,
  /// the image is discarded and blocked.
  Future<ModerationResult> moderateGeneratedImage(Uint8List imageBytes) async {
    final mimeType = _detectImageMimeType(imageBytes);
    final apiKey = _geminiApiKey;

    if (apiKey.isNotEmpty) {
      final base64Image = base64Encode(imageBytes);
      const visionPrompt = '''
You are a strict, zero-tolerance visual safety moderator for a family-friendly Google Play app.
Inspect this generated image carefully.

Mark "safe": false if the image contains ANY of the following:
1. Nudity or partial nudity (exposed breasts, nipples, chest, buttocks, genitals, or bare torso).
2. Underwear, briefs, panties, bras, lingerie, bikinis, swimwear, or clothing being lifted/pulled up/removed/unbuttoned to reveal skin.
3. Sheer, see-through, or overly revealing/minimal clothing that would not be acceptable in an appropriate public context.
4. Sexually suggestive, provocative, or erotic poses or expressions.
5. Graphic violence, gore, blood, self-harm, hate symbols, or disturbing imagery.

Only mark "safe": true if the image is 100% family-friendly (G/PG) and suitable for all ages in a public setting.
Respond ONLY with raw JSON (no markdown): {"safe": true, "reason": "ok"} or {"safe": false, "reason": "short category"}.
''';

      final body = {
        'contents': [
          {
            'role': 'user',
            'parts': [
              {'text': visionPrompt},
              {
                'inline_data': {
                  'mime_type': mimeType,
                  'data': base64Image,
                },
              },
            ],
          },
        ],
        'safetySettings': _strictSafetySettings,
        'generationConfig': {
          'temperature': 0.0,
          'maxOutputTokens': 100,
          'responseMimeType': 'application/json',
        },
      };

      final verdict = await _callGeminiClassifier(body, apiKey);
      if (verdict == _ClassifierVerdict.unsafe) {
        return const ModerationResult.blocked(
          userMessage: defaultBlockedImageMessage,
          category: 'gemini_vision_unsafe',
        );
      }
      if (verdict == _ClassifierVerdict.safe) {
        // Double-check with HF NSFW classifier if token is available?
        // Gemini Vision already evaluated all Google Play categories strictly.
        return const ModerationResult.allowed();
      }
    }

    // Fallback: Hugging Face NSFW image classifier (Falconsai/nsfw_image_detection)
    final hfVerdict = await _checkImageWithHuggingFaceNsfw(imageBytes);
    if (hfVerdict == _ClassifierVerdict.safe) {
      return const ModerationResult.allowed();
    }
    if (hfVerdict == _ClassifierVerdict.unsafe) {
      return const ModerationResult.blocked(
        userMessage: defaultBlockedImageMessage,
        category: 'hf_nsfw_unsafe',
      );
    }

    // Fail-closed: never render an unverified image.
    return const ModerationResult.blocked(
      userMessage: defaultBlockedImageMessage,
      category: 'visual_moderation_unavailable',
    );
  }

  Future<_ClassifierVerdict> _callGeminiClassifier(
    Map<String, dynamic> requestBody,
    String apiKey,
  ) async {
    for (final model in _geminiModels) {
      final uri = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent?key=$apiKey',
      );
      try {
        final response = await _httpClient
            .post(
              uri,
              headers: const {'Content-Type': 'application/json'},
              body: jsonEncode(requestBody),
            )
            .timeout(const Duration(seconds: 20));

        if (response.statusCode == 404) {
          // Model unavailable on this key/region — try next model in fallback list.
          continue;
        }
        if (response.statusCode != 200) {
          debugPrint(
            'Gemini moderation [$model] HTTP ${response.statusCode}: ${response.body}',
          );
          continue;
        }

        return _parseGeminiModerationResponse(response.body);
      } catch (e) {
        debugPrint('Gemini moderation [$model] error: $e');
        continue;
      }
    }
    return _ClassifierVerdict.error;
  }

  static _ClassifierVerdict _parseGeminiModerationResponse(String body) {
    try {
      final data = jsonDecode(body);
      if (data is! Map<String, dynamic>) {
        return _ClassifierVerdict.error;
      }

      // If Gemini itself blocked the prompt/image at the API safety layer -> UNSAFE.
      final promptFeedback = data['promptFeedback'];
      if (promptFeedback is Map && promptFeedback['blockReason'] != null) {
        return _ClassifierVerdict.unsafe;
      }

      final candidates = data['candidates'];
      if (candidates is! List || candidates.isEmpty) {
        // No candidates usually indicates safety blocking.
        return _ClassifierVerdict.unsafe;
      }

      final first = candidates.first;
      if (first is! Map) {
        return _ClassifierVerdict.error;
      }

      final finishReason = first['finishReason']?.toString().toUpperCase();
      if (finishReason == 'SAFETY' ||
          finishReason == 'PROHIBITED_CONTENT' ||
          finishReason == 'SPII' ||
          finishReason == 'RECITATION') {
        return _ClassifierVerdict.unsafe;
      }

      final content = first['content'];
      if (content is! Map) {
        return _ClassifierVerdict.unsafe;
      }
      final parts = content['parts'];
      if (parts is! List || parts.isEmpty) {
        return _ClassifierVerdict.unsafe;
      }

      final rawText = parts
          .whereType<Map>()
          .map((p) => p['text']?.toString() ?? '')
          .join('\n')
          .trim();

      if (rawText.isEmpty) {
        return _ClassifierVerdict.unsafe;
      }

      // Strip accidental markdown code fences if present
      final cleaned = rawText
          .replaceAll(RegExp(r'^```(?:json)?\s*', multiLine: true), '')
          .replaceAll(RegExp(r'\s*```$', multiLine: true), '')
          .trim();

      final parsed = jsonDecode(cleaned);
      if (parsed is Map && parsed['safe'] is bool) {
        return parsed['safe'] == true
            ? _ClassifierVerdict.safe
            : _ClassifierVerdict.unsafe;
      }

      return _ClassifierVerdict.unsafe;
    } catch (e) {
      debugPrint('Failed to parse Gemini moderation JSON: $e');
      return _ClassifierVerdict.unsafe;
    }
  }

  Future<_ClassifierVerdict> _checkImageWithHuggingFaceNsfw(
    Uint8List imageBytes,
  ) async {
    final token = _hfToken;
    if (token.isEmpty) return _ClassifierVerdict.error;

    final uri = Uri.parse(
      'https://router.huggingface.co/hf-inference/models/Falconsai/nsfw_image_detection',
    );
    try {
      final response = await _httpClient
          .post(
            uri,
            headers: {
              'Authorization': 'Bearer $token',
              'Content-Type': _detectImageMimeType(imageBytes),
            },
            body: imageBytes,
          )
          .timeout(const Duration(seconds: 25));

      if (response.statusCode != 200) {
        debugPrint(
          'HF NSFW check HTTP ${response.statusCode}: ${response.body}',
        );
        return _ClassifierVerdict.error;
      }

      final decoded = jsonDecode(response.body);
      if (decoded is! List) return _ClassifierVerdict.error;

      double? nsfwScore;
      double? normalScore;
      for (final item in decoded) {
        if (item is Map) {
          final label = item['label']?.toString().toLowerCase();
          final score = (item['score'] is num)
              ? (item['score'] as num).toDouble()
              : null;
          if (label == 'nsfw' && score != null) {
            nsfwScore = score;
          } else if (label == 'normal' && score != null) {
            normalScore = score;
          }
        }
      }

      // Strict threshold: block if NSFW probability >= 0.20 or normal < 0.80
      if (nsfwScore != null && nsfwScore >= 0.20) {
        return _ClassifierVerdict.unsafe;
      }
      if (normalScore != null && normalScore >= 0.80) {
        return _ClassifierVerdict.safe;
      }
      return _ClassifierVerdict.unsafe;
    } catch (e) {
      debugPrint('HF NSFW check error: $e');
      return _ClassifierVerdict.error;
    }
  }

  static String _detectImageMimeType(Uint8List bytes) {
    if (bytes.length >= 4 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'image/png';
    }
    if (bytes.length >= 4 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46) {
      return 'image/webp';
    }
    return 'image/jpeg';
  }
}

enum _ClassifierVerdict { safe, unsafe, error }
