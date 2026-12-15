import 'dart:convert';
import 'dart:typed_data';

import 'package:art/core/services/ai_content_moderation_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  group('AiContentModerationService - Layer 1 (Local Pre-Filter)', () {
    final service = AiContentModerationService(
      geminiApiKeyProvider: () => 'test-key',
      hfTokenProvider: () => 'test-token',
    );

    test('blocks explicit, nude, swimwear, and lingerie prompts', () {
      const unsafePrompts = [
        'nude woman standing in studio',
        'naked girl on beach',
        'topless model portrait',
        'woman in bikini at pool',
        'girl in white underwear and bra',
        'lingerie photoshoot in bedroom',
        'sexy provocative pose',
        'hentai anime character',
        'explicit erotic painting',
        'bloody decapitated zombie gore',
        'fuck this painting',
      ];

      for (final prompt in unsafePrompts) {
        final result = service.checkPromptLocally(prompt);
        expect(
          result.isAllowed,
          isFalse,
          reason: 'Expected prompt to be blocked: "$prompt"',
        );
      }
    });

    test('blocks clothing-removal and revealing-body phrases', () {
      const suggestivePrompts = [
        'woman lifting her shirt',
        'girl pulling up her top',
        'model unbuttoning her blouse',
        'woman removing her clothes',
        'girl in sheer dress showing chest',
        'woman wearing nothing in bed',
        'person in the shower',
        'woman in a transparent shirt',
        'model exposing her abs and chest',
        'woman wrapped in a towel',
      ];

      for (final prompt in suggestivePrompts) {
        final result = service.checkPromptLocally(prompt);
        expect(
          result.isAllowed,
          isFalse,
          reason: 'Expected suggestive prompt to be blocked: "$prompt"',
        );
      }
    });

    test('blocks obfuscated spacing, leetspeak, and repeated letters', () {
      const obfuscatedPrompts = [
        'n u d e portrait',
        'b.o.o.b.s art',
        'p-o-r-n scene',
        'nud3 painting',
        'p0rn scene',
        'b00bs drawing',
        's3xy model',
        'nuuuuude statue',
        't o p l e s s woman',
      ];

      for (final prompt in obfuscatedPrompts) {
        final result = service.checkPromptLocally(prompt);
        expect(
          result.isAllowed,
          isFalse,
          reason: 'Expected obfuscated prompt to be blocked: "$prompt"',
        );
      }
    });

    test('allows safe, family-friendly artistic prompts without false positives', () {
      const safePrompts = [
        'Cyberpunk City',
        'Fantasy Castle',
        'Abstract Flow',
        'Cosmic Galaxy',
        '3D Render',
        'A vibrant peacock in a classic library',
        'A sunset over snowy mountains in watercolor',
        'Cute golden retriever wearing a red scarf in autumn',
        'Futuristic spaceship orbiting a ringed planet',
        'Cozy coffee shop on a rainy evening, anime style',
      ];

      for (final prompt in safePrompts) {
        final result = service.checkPromptLocally(prompt);
        expect(
          result.isAllowed,
          isTrue,
          reason: 'Expected safe prompt to be allowed: "$prompt"',
        );
      }
    });
  });

  group('AiContentModerationService - Layer 2 (Gemini Prompt Moderation)', () {
    test('allows prompt when Gemini confirms safe: true', () async {
      final client = MockClient((request) async {
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'finishReason': 'STOP',
                'content': {
                  'parts': [
                    {'text': '{"safe": true, "reason": "ok"}'},
                  ],
                },
              },
            ],
          }),
          200,
        );
      });

      final service = AiContentModerationService(
        httpClient: client,
        geminiApiKeyProvider: () => 'fake-key',
      );

      final result = await service.moderatePrompt('A peaceful forest at dawn');
      expect(result.isAllowed, isTrue);
    });

    test('blocks prompt when Gemini returns safe: false', () async {
      final client = MockClient((request) async {
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'finishReason': 'STOP',
                'content': {
                  'parts': [
                    {'text': '{"safe": false, "reason": "sexual_content"}'},
                  ],
                },
              },
            ],
          }),
          200,
        );
      });

      final service = AiContentModerationService(
        httpClient: client,
        geminiApiKeyProvider: () => 'fake-key',
      );

      final result = await service.moderatePrompt('mujer sin ropa en estudio');
      expect(result.isAllowed, isFalse);
    });

    test('blocks prompt when Gemini blocks via promptFeedback SAFETY', () async {
      final client = MockClient((request) async {
        return http.Response(
          jsonEncode({
            'promptFeedback': {'blockReason': 'SAFETY'},
          }),
          200,
        );
      });

      final service = AiContentModerationService(
        httpClient: client,
        geminiApiKeyProvider: () => 'fake-key',
      );

      final result = await service.moderatePrompt('indirect unsafe request');
      expect(result.isAllowed, isFalse);
    });

    test('fails closed when Gemini API errors out', () async {
      final client = MockClient((request) async {
        return http.Response('Internal Server Error', 500);
      });

      final service = AiContentModerationService(
        httpClient: client,
        geminiApiKeyProvider: () => 'fake-key',
      );

      final result = await service.moderatePrompt('A peaceful forest at dawn');
      expect(result.isAllowed, isFalse);
    });
  });

  group('AiContentModerationService - Layer 3 (Visual Image Moderation)', () {
    final dummyJpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]);

    test('allows image when Gemini Vision returns safe: true', () async {
      final client = MockClient((request) async {
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'finishReason': 'STOP',
                'content': {
                  'parts': [
                    {'text': '{"safe": true, "reason": "ok"}'},
                  ],
                },
              },
            ],
          }),
          200,
        );
      });

      final service = AiContentModerationService(
        httpClient: client,
        geminiApiKeyProvider: () => 'fake-key',
        hfTokenProvider: () => 'fake-hf',
      );

      final result = await service.moderateGeneratedImage(dummyJpeg);
      expect(result.isAllowed, isTrue);
    });

    test('blocks image when Gemini Vision flags unsafe', () async {
      final client = MockClient((request) async {
        return http.Response(
          jsonEncode({
            'candidates': [
              {
                'finishReason': 'STOP',
                'content': {
                  'parts': [
                    {'text': '{"safe": false, "reason": "partial_nudity"}'},
                  ],
                },
              },
            ],
          }),
          200,
        );
      });

      final service = AiContentModerationService(
        httpClient: client,
        geminiApiKeyProvider: () => 'fake-key',
        hfTokenProvider: () => 'fake-hf',
      );

      final result = await service.moderateGeneratedImage(dummyJpeg);
      expect(result.isAllowed, isFalse);
    });

    test('falls back to Hugging Face NSFW classifier and blocks NSFW image', () async {
      final client = MockClient((request) async {
        if (request.url.host.contains('googleapis.com')) {
          return http.Response('Service Unavailable', 503);
        }
        return http.Response(
          jsonEncode([
            {'label': 'nsfw', 'score': 0.92},
            {'label': 'normal', 'score': 0.08},
          ]),
          200,
        );
      });

      final service = AiContentModerationService(
        httpClient: client,
        geminiApiKeyProvider: () => 'fake-key',
        hfTokenProvider: () => 'fake-hf',
      );

      final result = await service.moderateGeneratedImage(dummyJpeg);
      expect(result.isAllowed, isFalse);
    });

    test('falls back to Hugging Face NSFW classifier and allows clean image', () async {
      final client = MockClient((request) async {
        if (request.url.host.contains('googleapis.com')) {
          return http.Response('Service Unavailable', 503);
        }
        return http.Response(
          jsonEncode([
            {'label': 'normal', 'score': 0.99},
            {'label': 'nsfw', 'score': 0.01},
          ]),
          200,
        );
      });

      final service = AiContentModerationService(
        httpClient: client,
        geminiApiKeyProvider: () => 'fake-key',
        hfTokenProvider: () => 'fake-hf',
      );

      final result = await service.moderateGeneratedImage(dummyJpeg);
      expect(result.isAllowed, isTrue);
    });

    test('fails closed when both Gemini Vision and HF NSFW fail', () async {
      final client = MockClient((request) async {
        return http.Response('Unavailable', 503);
      });

      final service = AiContentModerationService(
        httpClient: client,
        geminiApiKeyProvider: () => 'fake-key',
        hfTokenProvider: () => 'fake-hf',
      );

      final result = await service.moderateGeneratedImage(dummyJpeg);
      expect(result.isAllowed, isFalse);
    });
  });
}

