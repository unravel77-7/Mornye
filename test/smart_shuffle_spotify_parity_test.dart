import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mornye/services/music_player_service.dart';
import 'package:mornye/services/smart_shuffle/brain/byok_ai_curator.dart';
import 'package:mornye/services/smart_shuffle/brain/deezer_listenbrainz_source.dart';
import 'package:mornye/services/smart_shuffle/brain/local_taste_profiler.dart';
import 'package:mornye/services/smart_shuffle/brain/smart_shuffle_brain.dart';
import 'package:mornye/services/smart_shuffle/cache/mornye_track_resolver.dart';
import 'package:mornye/services/smart_shuffle/cache/smart_shuffle_prefetcher.dart';
import 'package:mornye/services/smart_shuffle/cache/temp_track_cache.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_interfaces.dart';
import 'package:mornye/services/smart_shuffle/models/smart_shuffle_models.dart';
import 'package:mornye/services/smart_shuffle/smart_shuffle_coordinator.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemoryKeyStore implements SmartShuffleKeyStore {
  _MemoryKeyStore(this.keys);
  final Map<AiProviderType, String> keys;

  @override
  Future<String?> readRaw(AiProviderType provider) async => keys[provider];

  @override
  Future<String> loadApiKey(AiProviderType provider) async =>
      keys[provider] ?? '';

  @override
  Future<void> saveApiKey(AiProviderType provider, String apiKey) async {
    keys[provider] = apiKey;
  }

  @override
  Future<void> clearApiKey(AiProviderType provider) async {
    keys.remove(provider);
  }

  @override
  Future<void> clearAllApiKeys() async {
    keys.clear();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('smart_shuffle_parity_');
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  LocalTasteProfiler createProfiler() {
    return LocalTasteProfiler(
      directoryProvider: () async => tempDir,
      seedFromListeningStats: false,
    );
  }

  group('Spotify-parity Smart Shuffle grounding & ranking', () {
    test('rejects homonym playlists without matching seed artist', () async {
      final client = MockClient((request) async {
        final path = request.url.path;
        if (path == '/search/playlist') {
          return http.Response(
            jsonEncode({
              'data': [
                {'id': '101', 'nb_tracks': 20},
                {'id': '102', 'nb_tracks': 20},
              ],
            }),
            200,
          );
        }
        if (path == '/playlist/101/tracks') {
          // Wrong-genre Reggae playlist (no Shubh track present).
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'id': '1',
                  'title': 'Kingston Town',
                  'artist': {'id': '9', 'name': 'UB40'},
                  'album': {'id': '90', 'title': 'Labour of Love II'},
                  'rank': 800000,
                },
                {
                  'id': '2',
                  'title': 'Could You Be Loved',
                  'artist': {'id': '10', 'name': 'Bob Marley'},
                  'album': {'id': '91', 'title': 'Uprising'},
                  'rank': 850000,
                },
              ],
            }),
            200,
          );
        }
        if (path == '/playlist/102/tracks') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'id': '3',
                  'title': 'One Love',
                  'artist': {'id': '77', 'name': 'Shubh'},
                  'album': {'id': '92', 'title': 'One Love'},
                  'rank': 900000,
                },
                {
                  'id': '4',
                  'title': 'No Love',
                  'artist': {'id': '77', 'name': 'Shubh'},
                  'album': {'id': '93', 'title': 'Still Rollin'},
                  'rank': 910000,
                },
                {
                  'id': '5',
                  'title': 'For A Reason',
                  'artist': {'id': '78', 'name': 'Karan Aujla'},
                  'album': {'id': '94', 'title': 'P-POP Culture'},
                  'rank': 890000,
                },
              ],
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      final source = DeezerListenBrainzSource(client: client);
      final picks = await source.fetchPublicPlaylistCoOccurrence(
        title: 'One Love',
        artist: 'Shubh',
      );
      final titles = picks.map((p) => p.title).toList();
      expect(titles, containsAll(['No Love', 'For A Reason']));
      expect(titles, isNot(contains('Kingston Town')));
      expect(titles, isNot(contains('Could You Be Loved')));
    });

    test('extracts MusicBrainz artistIdentity and artistTop hits', () async {
      final client = MockClient((request) async {
        final host = request.url.host;
        final path = request.url.path;
        if (host == 'api.deezer.com' && path == '/search/track') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'id': '300',
                  'title': 'One Love',
                  'artist': {'id': '77', 'name': 'Shubh'},
                  'album': {'id': '92', 'title': 'One Love'},
                  'rank': 900000,
                },
              ],
            }),
            200,
          );
        }
        if (host == 'api.deezer.com' && path == '/track/300') {
          return http.Response(
            jsonEncode({'id': '300', 'bpm': 98, 'rank': 900000}),
            200,
          );
        }
        if (host == 'api.deezer.com' && path == '/artist/77/top') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'id': '301',
                  'title': 'Cheques',
                  'artist': {'id': '77', 'name': 'Shubh'},
                  'album': {'id': '93', 'title': 'Still Rollin'},
                  'rank': 920000,
                },
              ],
            }),
            200,
          );
        }
        if (host == 'musicbrainz.org' && path == '/ws/2/artist/') {
          return http.Response(
            jsonEncode({
              'artists': [
                {
                  'id': 'mb-shubh',
                  'name': 'Shubh',
                  'country': 'IN',
                  'area': {'name': 'Punjab'},
                  'disambiguation': 'Punjabi singer-rapper',
                  'tags': [
                    {'name': 'punjabi hip hop', 'count': 12},
                  ],
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'data': const <Object?>[]}), 200);
      });

      final source = DeezerListenBrainzSource(client: client);
      final webContext = await source.fetchSeedWebContext(
        artist: 'Shubh',
        title: 'One Love',
      );
      expect(
        webContext['artistIdentity'],
        equals('Shubh (Punjab, Punjabi singer-rapper)'),
      );
      expect(webContext['tags'], equals(['punjabi hip hop']));

      final similar = await source.fetchSimilarTracks(
        artist: 'Shubh',
        title: 'One Love',
      );
      expect(similar.map((s) => s.title), contains('Cheques'));
    });

    test('collab seed anchors to listener-preferred artist & exposes lovedTaste', () async {
      final profiler = createProfiler();
      await profiler.initialize();
      await profiler.recordFeedback(
        TrackFeedbackEvent(
          trackId: 'diljit-1',
          source: 'local:diljit',
          title: 'Born to Shine',
          artist: 'Diljit Dosanjh',
          genre: 'Punjabi Pop',
          kind: TrackFeedbackKind.completed,
          listenedMs: 180000,
          durationMs: 185000,
          occurredAt: DateTime.now(),
        ),
      );
      expect(profiler.artistAffinity('Diljit Dosanjh'), greaterThan(0));
      expect(profiler.artistAffinity('Daddy Yankee'), equals(0));

      Map<String, dynamic>? capturedAiPayload;
      final graphHttp = MockClient((request) async {
        final host = request.url.host;
        final path = request.url.path;
        if (host == 'api.deezer.com' && path == '/search/artist') {
          final q = request.url.queryParameters['q'] ?? '';
          if (q.contains('Diljit')) {
            return http.Response(
              jsonEncode({
                'data': [
                  {'id': '555', 'name': 'Diljit Dosanjh'},
                ],
              }),
              200,
            );
          }
        }
        if (host == 'api.deezer.com' && path == '/artist/555/top') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'id': '556',
                  'title': 'Lover',
                  'artist': {'id': '555', 'name': 'Diljit Dosanjh'},
                  'album': {'id': '55', 'title': 'MoonChild Era'},
                  'rank': 880000,
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'data': const <Object?>[]}), 200);
      });

      final aiHttp = MockClient((request) async {
        final decoded = jsonDecode(request.body) as Map<String, dynamic>;
        final messages = decoded['messages'] as List<dynamic>;
        final userContent = (messages.last as Map)['content'] as String;
        capturedAiPayload = jsonDecode(userContent) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content': jsonEncode({
                    'discoveries': [
                      {
                        'title': 'G.O.A.T.',
                        'artist': 'Diljit Dosanjh',
                        'genre': 'Punjabi Pop',
                        'lane': 'core',
                        'reason': 'Matches Diljit Dosanjh collab anchor',
                      },
                    ],
                    'ranked': [
                      {'index': 0, 'boost': 0.95, 'reason': 'Popular Diljit hit'},
                    ],
                  }),
                },
              },
            ],
          }),
          200,
        );
      });

      final brain = SmartShuffleBrain(
        graphSource: DeezerListenBrainzSource(client: graphHttp),
        tasteProfiler: profiler,
        aiCurator: ByokAiCurator(
          client: aiHttp,
          keyStore: _MemoryKeyStore({AiProviderType.groq: 'test-key'}),
        ),
      );

      final picks = await brain.pickNextTracks(
        currentTrack: const SmartShuffleCandidate(
          id: 'seed-pokito',
          title: 'Pokito',
          artist: 'Daddy Yankee, Diljit Dosanjh',
          source: 'temp:pokito',
          origin: CandidateOrigin.extension,
        ),
        recentHistory: const [],
        upcomingQueue: const [],
        config: const SmartShuffleConfig(
          aiProvider: AiProviderType.groq,
          aiModel: 'openai/gpt-oss-120b',
        ),
        count: 4,
      );

      expect(capturedAiPayload, isNotNull);
      final webContext =
          capturedAiPayload!['webContext'] as Map<String, dynamic>?;
      expect(webContext?['preferredAnchorArtist'], equals('Diljit Dosanjh'));
      final listenerTaste =
          capturedAiPayload!['listenerTaste'] as Map<String, dynamic>?;
      expect(listenerTaste?['lovedArtists'], contains('Diljit Dosanjh'));
      expect(listenerTaste?['lovedTracks'], contains('Born to Shine - Diljit Dosanjh'));
      expect(
        picks.map((p) => p.title),
        containsAll(['Lover', 'G.O.A.T.']),
      );
      expect(picks.every((p) => !p.artist.contains('Daddy Yankee')), isTrue);
    });

    test('variant seed unlocks sibling speed edits while AI preserves motif uploader cuts', () async {
      final profiler = createProfiler();
      await profiler.initialize();

      final aiHttp = MockClient((request) async {
        final decoded = jsonDecode(request.body) as Map<String, dynamic>;
        final messages = decoded['messages'] as List<dynamic>;
        final userContent = (messages.last as Map)['content'] as String;
        final payload = jsonDecode(userContent) as Map<String, dynamic>;
        expect(payload['isVariantSeed'], isTrue);
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content': jsonEncode({
                    'discoveries': [
                      {
                        'title': 'Illusionary Daytime x En Nuit (Slowed)',
                        'artist': 'noturgf',
                        'genre': 'Electronic',
                        'lane': 'core',
                        'reason': 'Sibling slowed variant',
                      },
                      {
                        'title': 'Illusionary Daytime (Instrumental)',
                        'artist': 'Gentlemen',
                        'genre': 'Electronic',
                        'lane': 'core',
                        'reason': 'Instrumental version of same motif',
                      },
                      {
                        'title': 'Completely Unrelated Song',
                        'artist': 'noturgf',
                        'genre': 'Electronic',
                        'lane': 'fresh',
                        'reason': 'Bad hallucinated pairing',
                      },
                    ],
                    'ranked': const <Object?>[],
                  }),
                },
              },
            ],
          }),
          200,
        );
      });

      final curator = ByokAiCurator(
        client: aiHttp,
        keyStore: _MemoryKeyStore({AiProviderType.groq: 'test-key'}),
      );

      final ranked = await curator.rerankAndExpandCandidates(
        currentTrack: const SmartShuffleCandidate(
          id: 'seed-edit',
          title: 'Illusionary Daytime x En Nuit',
          artist: 'noturgf',
          source: 'temp:edit',
          origin: CandidateOrigin.extension,
        ),
        candidates: const [],
        tasteProfile: await profiler.buildSummary(),
        config: const SmartShuffleConfig(
          aiProvider: AiProviderType.groq,
          aiModel: 'openai/gpt-oss-120b',
        ),
        webContext: const <String, Object?>{'isMashupOrEdit': true},
      );

      final titles = ranked.map((r) => r.title).toList();
      expect(
        titles,
        containsAll([
          'Illusionary Daytime x En Nuit (Slowed)',
          'Illusionary Daytime (Instrumental)',
        ]),
      );
      expect(titles, isNot(contains('Completely Unrelated Song')));
    });

    test('quoted anime OST recovers real composer album and blocks loud shonen rock', () async {
      final profiler = createProfiler();
      await profiler.initialize();

      final graphHttp = MockClient((request) async {
        final host = request.url.host;
        final path = request.url.path;
        if (host == 'api.deezer.com' && path == '/search/track') {
          final q = request.url.queryParameters['q'] ?? '';
          if (q.contains('Chainsaw Man Reze Arc')) {
            return http.Response(
              jsonEncode({
                'data': [
                  {
                    'id': '900',
                    'title': 'in the sea',
                    'artist': {'id': '88', 'name': 'Kensuke Ushio'},
                    'album': {'id': '880', 'title': 'Chainsaw Man - The Movie: Reze Arc'},
                    'rank': 650000,
                  },
                ],
              }),
              200,
            );
          }
          return http.Response(jsonEncode({'data': const <Object?>[]}), 200);
        }
        if (host == 'api.deezer.com' && path == '/track/900') {
          return http.Response(
            jsonEncode({'id': '900', 'bpm': 76, 'rank': 650000}),
            200,
          );
        }
        if (host == 'api.deezer.com' && path == '/album/880') {
          return http.Response(
            jsonEncode({
              'id': '880',
              'title': 'Chainsaw Man - The Movie: Reze Arc',
              'tracks': {
                'data': [
                  {
                    'id': '901',
                    'title': 'in the pool',
                    'artist': {'id': '88', 'name': 'Kensuke Ushio'},
                    'rank': 710000,
                  },
                ],
              },
            }),
            200,
          );
        }
        if (host == 'musicbrainz.org' && path == '/ws/2/artist/') {
          return http.Response(
            jsonEncode({
              'artists': [
                {
                  'id': 'mb-ushio',
                  'name': 'Kensuke Ushio',
                  'country': 'JP',
                  'disambiguation': 'Japanese film & anime composer',
                  'tags': [
                    {'name': 'soundtrack', 'count': 10},
                  ],
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'data': const <Object?>[]}), 200);
      });

      final brain = SmartShuffleBrain(
        graphSource: DeezerListenBrainzSource(client: graphHttp),
        tasteProfiler: profiler,
      );

      final picks = await brain.pickNextTracks(
        currentTrack: const SmartShuffleCandidate(
          id: 'seed-reze',
          title: 'In the sea "Chainsaw Man: Reze Arc"',
          artist: 'Tsuyu',
          source: 'temp:reze',
          origin: CandidateOrigin.extension,
          score: 0.9,
        ),
        recentHistory: const [],
        upcomingQueue: const [],
        config: const SmartShuffleConfig(
          aiProvider: AiProviderType.none,
          discoveryLevel: 0.25,
        ),
        count: 4,
      );

      expect(picks.map((p) => p.title), contains('in the pool'));

      final graphSource = DeezerListenBrainzSource(client: graphHttp);
      final webCtx = await graphSource.fetchSeedWebContext(
        artist: 'Tsuyu',
        title: 'In the sea "Chainsaw Man: Reze Arc"',
      );
      expect(webCtx['resolvedSeedArtist'], equals('Kensuke Ushio'));
      expect(webCtx['isSoundtrackSeed'], isTrue);
      expect(webCtx['albumCoOccurrence'], contains('in the pool - Kensuke Ushio'));
    });

    test('opening session prefers famous artistTop hits over peers while sinking flops', () async {
      final profiler = createProfiler();
      await profiler.initialize();

      final graphHttp = MockClient((request) async {
        final host = request.url.host;
        final path = request.url.path;
        if (host == 'api.deezer.com' && path == '/search/track') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'id': '300',
                  'title': 'One Love',
                  'artist': {'id': '77', 'name': 'Shubh'},
                  'album': {'id': '92', 'title': 'One Love'},
                  'rank': 900000,
                },
              ],
            }),
            200,
          );
        }
        if (host == 'api.deezer.com' && path == '/artist/77/top') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'id': '301',
                  'title': 'Cheques',
                  'artist': {'id': '77', 'name': 'Shubh'},
                  'album': {'id': '93', 'title': 'Still Rollin'},
                  'rank': 920000,
                },
                {
                  'id': '302',
                  'title': 'Obscure Intro Flop',
                  'artist': {'id': '77', 'name': 'Shubh'},
                  'album': {'id': '93', 'title': 'Still Rollin'},
                  'rank': 35000,
                },
              ],
            }),
            200,
          );
        }
        if (host == 'api.deezer.com' && path == '/search/playlist') {
          return http.Response(
            jsonEncode({
              'data': [
                {'id': '201', 'nb_tracks': 15},
              ],
            }),
            200,
          );
        }
        if (host == 'api.deezer.com' && path == '/playlist/201/tracks') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'id': '300',
                  'title': 'One Love',
                  'artist': {'id': '77', 'name': 'Shubh'},
                  'album': {'id': '92', 'title': 'One Love'},
                  'rank': 900000,
                },
                {
                  'id': '401',
                  'title': 'Excuses',
                  'artist': {'id': '79', 'name': 'AP Dhillon'},
                  'album': {'id': '95', 'title': 'Hidden Gems'},
                  'rank': 890000,
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'data': const <Object?>[]}), 200);
      });

      final brain = SmartShuffleBrain(
        graphSource: DeezerListenBrainzSource(client: graphHttp),
        tasteProfiler: profiler,
      );

      final picks = await brain.pickNextTracks(
        currentTrack: const SmartShuffleCandidate(
          id: 'seed-one-love',
          title: 'One Love',
          artist: 'Shubh',
          source: 'temp:onelove',
          origin: CandidateOrigin.extension,
        ),
        recentHistory: const [],
        upcomingQueue: const [],
        config: const SmartShuffleConfig(
          aiProvider: AiProviderType.none,
          discoveryLevel: 0.25,
        ),
        count: 3,
      );

      final titles = picks.map((p) => p.title).toList();
      expect(titles.first, equals('Cheques'));
      expect(
        titles.indexOf('Excuses'),
        lessThan(titles.indexOf('Obscure Intro Flop')),
      );
    });

    test('searchExtensions mutes failing 403/verification extensions after first failure', () async {
      final calls = <String, int>{};
      final resolver = MornyeTrackResolver(
        getInstalledExtensions: () async => <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'bugs-music',
            'name': 'Bugs',
            'display_name': 'Bugs',
            'version': '1.0.0',
            'description': 'Bugs',
            'enabled': true,
            'status': 'ready',
            'search_behavior': <String, dynamic>{'enabled': true},
          },
          <String, dynamic>{
            'id': 'working-ext',
            'name': 'Working',
            'display_name': 'Working',
            'version': '1.0.0',
            'description': 'Working',
            'enabled': true,
            'status': 'ready',
            'search_behavior': <String, dynamic>{'enabled': true},
          },
        ],
        searchMetadataProviders: (
          query, {
          filter = 'track',
          limit = 15,
          includeExtensions = false,
        }) async => const [],
        customSearchExtension: (extId, query, {options, cancelPrevious = false}) async {
          calls[extId] = (calls[extId] ?? 0) + 1;
          if (extId == 'bugs-music') {
            throw Exception('Bugs HTTP error 403');
          }
          return [
            {
              'id': 'hit-1',
              'name': 'Cheques',
              'artists': 'Shubh',
              'provider_id': 'working-ext',
            },
          ];
        },
      );

      await resolver.searchExtensions(query: 'Cheques Shubh', limit: 1);
      await resolver.searchExtensions(query: 'No Love Shubh', limit: 1);

      expect(calls['bugs-music'], equals(1));
      expect(calls['working-ext'], equals(2));
    });

    test('iTunes fallback populates artistTop hits when Deezer returns empty data[]', () async {
      final profiler = createProfiler();
      await profiler.initialize();

      final mockHttp = MockClient((request) async {
        final host = request.url.host;
        final path = request.url.path;
        if (host == 'api.deezer.com') {
          if (path == '/search/artist') {
            return http.Response(
              jsonEncode({
                'data': [
                  {'id': '290', 'name': 'Tame Impala'},
                ],
                'total': 1,
              }),
              200,
            );
          }
          // Simulate regional license empty data[] on Deezer track/artist/top/album endpoints.
          return http.Response(jsonEncode({'data': const <Object?>[], 'total': 50}), 200);
        }
        if (host == 'itunes.apple.com' && path == '/search') {
          final entity = request.url.queryParameters['entity'] ?? '';
          if (entity == 'musicArtist') {
            return http.Response(
              jsonEncode({
                'results': [
                  {
                    'artistName': 'Tame Impala',
                    'artistId': 290242959,
                    'primaryGenreName': 'Alternative',
                  },
                ],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'results': [
                {
                  'wrapperType': 'track',
                  'trackId': 11,
                  'trackName': 'Let It Happen',
                  'artistId': 290242959,
                  'artistName': 'Tame Impala',
                  'collectionId': 777,
                  'collectionName': 'Currents',
                  'primaryGenreName': 'Alternative',
                  'trackTimeMillis': 467000,
                },
              ],
            }),
            200,
          );
        }
        if (host == 'itunes.apple.com' && path == '/lookup') {
          return http.Response(
            jsonEncode({
              'results': [
                {'wrapperType': 'artist', 'artistId': 290242959},
                {
                  'wrapperType': 'track',
                  'trackId': 12,
                  'trackName': 'The Less I Know the Better',
                  'artistId': 290242959,
                  'artistName': 'Tame Impala',
                  'collectionId': 777,
                  'collectionName': 'Currents',
                  'primaryGenreName': 'Alternative',
                },
                {
                  'wrapperType': 'track',
                  'trackId': 13,
                  'trackName': 'Borderline',
                  'artistId': 290242959,
                  'artistName': 'Tame Impala',
                  'collectionId': 778,
                  'collectionName': 'The Slow Rush',
                  'primaryGenreName': 'Alternative',
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'data': const <Object?>[]}), 200);
      });

      final source = DeezerListenBrainzSource(client: mockHttp);
      final webCtx = await source.fetchSeedWebContext(
        artist: 'Tame Impala',
        title: 'Let It Happen',
      );
      expect(webCtx['seedGenre'], equals('Alternative'));
      expect(
        webCtx['artistTopHits'],
        containsAll([
          'The Less I Know the Better - Tame Impala',
          'Borderline - Tame Impala',
        ]),
      );

      final brain = SmartShuffleBrain(
        graphSource: source,
        tasteProfiler: profiler,
      );
      final picks = await brain.pickNextTracks(
        currentTrack: const SmartShuffleCandidate(
          id: 'seed-tame',
          title: 'Let It Happen',
          artist: 'Tame Impala',
          source: 'temp:tame',
          origin: CandidateOrigin.extension,
        ),
        recentHistory: const [],
        upcomingQueue: const [],
        config: const SmartShuffleConfig(
          aiProvider: AiProviderType.none,
          discoveryLevel: 0.25,
        ),
        count: 3,
      );
      expect(
        picks.map((p) => p.title),
        containsAll(['The Less I Know the Better', 'Borderline']),
      );
    });

    test('Groq HTTP 429 on 120b falls back to 20b on same turn', () async {
      final profiler = createProfiler();
      await profiler.initialize();
      final requestedModels = <String>[];

      final aiHttp = MockClient((request) async {
        final decoded = jsonDecode(request.body) as Map<String, dynamic>;
        final model = decoded['model']?.toString() ?? '';
        requestedModels.add(model);
        if (model == 'openai/gpt-oss-120b') {
          return http.Response(
            jsonEncode({
              'error': {'message': 'Rate limit exceeded'},
            }),
            429,
          );
        }
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content': jsonEncode({
                    'discoveries': [
                      {
                        'title': 'Borderline',
                        'artist': 'Tame Impala',
                        'genre': 'Alternative',
                        'lane': 'core',
                        'reason': 'Recovered via fallback model',
                      },
                    ],
                    'ranked': const <Object?>[],
                  }),
                },
              },
            ],
          }),
          200,
        );
      });

      final curator = ByokAiCurator(
        client: aiHttp,
        keyStore: _MemoryKeyStore({AiProviderType.groq: 'test-key'}),
      );

      final result = await curator.rerankAndExpandCandidates(
        currentTrack: const SmartShuffleCandidate(
          id: 'seed-tame',
          title: 'Let It Happen',
          artist: 'Tame Impala',
          source: 'temp:tame',
          origin: CandidateOrigin.extension,
        ),
        candidates: const [],
        tasteProfile: await profiler.buildSummary(),
        config: const SmartShuffleConfig(
          aiProvider: AiProviderType.groq,
          aiModel: 'openai/gpt-oss-120b',
        ),
      );

      expect(requestedModels, equals(['openai/gpt-oss-120b', 'openai/gpt-oss-20b']));
      expect(result.map((r) => r.title), contains('Borderline'));
    });

    test('OST search popularity & interlude filter outrank disc-ordered bridges and allow cross-OST peers', () async {
      final profiler = createProfiler();
      await profiler.initialize();

      final mockHttp = MockClient((request) async {
        final host = request.url.host;
        final path = request.url.path;
        if (host == 'api.deezer.com') {
          return http.Response(jsonEncode({'data': const <Object?>[], 'total': 10}), 200);
        }
        if (host == 'itunes.apple.com' && path == '/search') {
          final term = request.url.queryParameters['term'] ?? '';
          if (term.contains('CHAINSAW MAN')) {
            return http.Response(
              jsonEncode({
                'results': [
                  {
                    'wrapperType': 'track',
                    'trackId': 201,
                    'trackName': 'Reze',
                    'artistId': 939561587,
                    'artistName': 'kensuke ushio',
                    'collectionId': 1837521647,
                    'collectionName': 'CHAINSAW MAN THE MOVIE: REZE ARC (original soundtrack)',
                    'primaryGenreName': 'Soundtrack',
                    'trackTimeMillis': 75000,
                  },
                  {
                    'wrapperType': 'track',
                    'trackId': 202,
                    'trackName': 'in the sea',
                    'artistId': 939561587,
                    'artistName': 'kensuke ushio',
                    'collectionId': 1837521647,
                    'collectionName': 'CHAINSAW MAN THE MOVIE: REZE ARC (original soundtrack)',
                    'primaryGenreName': 'Soundtrack',
                    'trackTimeMillis': 66000,
                  },
                ],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'results': [
                {
                  'wrapperType': 'track',
                  'trackId': 200,
                  'trackName': 'in the pool',
                  'artistId': 939561587,
                  'artistName': 'kensuke ushio',
                  'collectionId': 1837521647,
                  'collectionName': 'CHAINSAW MAN THE MOVIE: REZE ARC (original soundtrack)',
                  'primaryGenreName': 'Soundtrack',
                  'trackTimeMillis': 245000,
                },
              ],
            }),
            200,
          );
        }
        if (host == 'itunes.apple.com' && path == '/lookup') {
          final id = request.url.queryParameters['id'] ?? '';
          if (id == '1837521647') {
            return http.Response(
              jsonEncode({
                'results': [
                  {'wrapperType': 'collection', 'collectionId': 1837521647},
                  {
                    'wrapperType': 'track',
                    'trackId': 205,
                    'trackName': 'daydream',
                    'artistId': 939561587,
                    'artistName': 'kensuke ushio',
                    'collectionId': 1837521647,
                    'collectionName': 'CHAINSAW MAN THE MOVIE: REZE ARC (original soundtrack)',
                    'primaryGenreName': 'Soundtrack',
                    'trackTimeMillis': 25000,
                  },
                  {
                    'wrapperType': 'track',
                    'trackId': 206,
                    'trackName': 'past',
                    'artistId': 939561587,
                    'artistName': 'kensuke ushio',
                    'collectionId': 1837521647,
                    'collectionName': 'CHAINSAW MAN THE MOVIE: REZE ARC (original soundtrack)',
                    'primaryGenreName': 'Soundtrack',
                    'trackTimeMillis': 73000,
                  },
                ],
              }),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'results': [
                {'wrapperType': 'artist', 'artistId': 939561587},
                {
                  'wrapperType': 'track',
                  'trackId': 203,
                  'trackName': 'lit(var)',
                  'artistId': 939561587,
                  'artistName': 'kensuke ushio',
                  'collectionId': 1111,
                  'collectionName': 'A Silent Voice',
                  'primaryGenreName': 'Soundtrack',
                  'trackTimeMillis': 135000,
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'data': const <Object?>[]}), 200);
      });

      final aiHttp = MockClient((request) async {
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {
                  'content': jsonEncode({
                    'discoveries': [
                      {
                        'title': 'You Are Not Suguru Geto',
                        'artist': 'Yoshimasa Terui',
                        'genre': 'Soundtrack',
                        'lane': 'fresh',
                        'reason': 'Matching quiet emotional anime piano peer',
                      },
                    ],
                    'ranked': const <Object?>[],
                  }),
                },
              },
            ],
          }),
          200,
        );
      });

      final brain = SmartShuffleBrain(
        graphSource: DeezerListenBrainzSource(client: mockHttp),
        tasteProfiler: profiler,
        aiCurator: ByokAiCurator(
          client: aiHttp,
          keyStore: _MemoryKeyStore({AiProviderType.groq: 'test-key'}),
        ),
      );

      final picks = await brain.pickNextTracks(
        currentTrack: const SmartShuffleCandidate(
          id: 'seed-pool',
          title: 'in the pool',
          artist: 'kensuke ushio',
          durationMs: 245000,
          source: 'temp:pool',
          origin: CandidateOrigin.extension,
        ),
        recentHistory: const [],
        upcomingQueue: const [],
        config: const SmartShuffleConfig(
          aiProvider: AiProviderType.groq,
          aiModel: 'openai/gpt-oss-120b',
          discoveryLevel: 0.25,
        ),
        count: 4,
      );

      final titles = picks.map((p) => p.title).toList();
      expect(titles, isNot(contains('daydream')));
      expect(titles, containsAll(['Reze', 'in the sea', 'You Are Not Suguru Geto']));
    });

    test('Romanized Arabic seed protects Arabic peers & blocks Bollywood/Western pop bleed', () async {
      final profiler = createProfiler();
      await profiler.initialize();

      final mockHttp = MockClient((request) async {
        final host = request.url.host;
        final path = request.url.path;
        if (host == 'api.deezer.com') {
          return http.Response(jsonEncode({'data': const <Object?>[], 'total': 10}), 200);
        }
        if (host == 'itunes.apple.com' && path == '/search') {
          return http.Response(
            jsonEncode({
              'results': [
                {
                  'wrapperType': 'track',
                  'trackId': 501,
                  'trackName': 'Tamly Maak',
                  'artistId': 601,
                  'artistName': 'Amr Diab',
                  'collectionId': 701,
                  'collectionName': 'Tamally Maak',
                  'primaryGenreName': 'Egyptian Pop',
                  'trackTimeMillis': 260000,
                },
              ],
            }),
            200,
          );
        }
        if (host == 'itunes.apple.com' && path == '/lookup') {
          return http.Response(
            jsonEncode({
              'results': [
                {'wrapperType': 'artist', 'artistId': 601},
                {
                  'wrapperType': 'track',
                  'trackId': 502,
                  'trackName': 'El Alem Allah',
                  'artistId': 601,
                  'artistName': 'Amr Diab',
                  'collectionId': 701,
                  'collectionName': 'Tamally Maak',
                  'primaryGenreName': 'Egyptian Pop',
                  'trackTimeMillis': 240000,
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'data': const <Object?>[]}), 200);
      });

      final aiHttp = MockClient((request) async {
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'choices': [
                {
                  'message': {
                    'content': jsonEncode({
                      'discoveries': [
                        {
                          'title': 'تملي معاك',
                          'artist': 'عمرو دياب',
                          'genre': 'Arabic Pop',
                          'lane': 'fresh',
                          'reason': 'Classic Arabic hit',
                        },
                        {
                          'title': 'Bad Bollywood Bleed',
                          'artist': 'Random Hindi Singer',
                          'genre': 'Bollywood',
                          'lane': 'fresh',
                          'reason': 'Clashing Hindi taste bleed',
                        },
                      ],
                      'ranked': const <Object?>[],
                    }),
                  },
                },
              ],
            }),
          ),
          200,
        );
      });

      final brain = SmartShuffleBrain(
        graphSource: DeezerListenBrainzSource(client: mockHttp),
        tasteProfiler: profiler,
        aiCurator: ByokAiCurator(
          client: aiHttp,
          keyStore: _MemoryKeyStore({AiProviderType.groq: 'test-key'}),
        ),
      );

      final picks = await brain.pickNextTracks(
        currentTrack: const SmartShuffleCandidate(
          id: 'seed-arabic',
          title: 'Tamly Maak',
          artist: 'Amr Diab',
          source: 'temp:arabic',
          origin: CandidateOrigin.extension,
        ),
        recentHistory: const [],
        upcomingQueue: const [],
        config: const SmartShuffleConfig(
          aiProvider: AiProviderType.groq,
          aiModel: 'openai/gpt-oss-120b',
          discoveryLevel: 0.25,
        ),
        count: 3,
      );

      final arabicTrack = picks.firstWhere((p) => p.title == 'تملي معاك');
      final hindiBleed = picks.firstWhere((p) => p.title == 'Bad Bollywood Bleed');
      expect(arabicTrack.score, greaterThan(hindiBleed.score));
    });
  });

  group('Smart Shuffle 2.0: buffer, loved tracks, pivot & verification', () {
    test('config defaults to 6 ahead, migrates v2->v3, and round-trips custom lists', () {
      const cfg = SmartShuffleConfig();
      expect(cfg.prefetchAheadCount, 6);
      expect(cfg.prioritizeLovedTracks, isTrue);

      final v2Migrated = SmartShuffleConfig.fromJson(const <String, dynamic>{
        'configVersion': 2,
        'mode': 'smartShuffle',
        'prefetchAheadCount': 4,
      });
      expect(v2Migrated.prefetchAheadCount, 6);

      final saved = cfg.copyWith(
        prioritizeLovedTracks: false,
        customSeedPreferences: const ['Shubh', 'in the sea'],
        blockedArtists: const ['Drake'],
        ignoredVerificationExtensions: const ['tidal-web', 'amazon'],
      );
      final restored = SmartShuffleConfig.fromJson(saved.toJson());
      expect(restored.prioritizeLovedTracks, isFalse);
      expect(restored.customSeedPreferences, ['Shubh', 'in the sea']);
      expect(restored.blockedArtists, ['Drake']);
      expect(restored.ignoredVerificationExtensions, ['tidal-web', 'amazon']);
    });

    test('boosts matching loved tracks & custom prefs, enforces blockedArtists, and filters Devilman on quiet OST', () async {
      final profiler = createProfiler();
      await profiler.initialize();
      profiler.setLovedCollections(
        lovedTracks: const [
          SmartShuffleCandidate(
            id: 'loved-1',
            title: 'the city mouse and the country mouse',
            artist: 'Kensuke Ushio',
            album: 'Chainsaw Man - The Movie: Reze Arc (OST)',
            genre: 'Soundtrack',
            durationMs: 145000,
            source: '',
            origin: CandidateOrigin.extension,
          ),
          SmartShuffleCandidate(
            id: 'loved-2',
            title: 'Unrelated Banger',
            artist: 'Random Punjabi Artist',
            genre: 'Punjabi Pop',
            durationMs: 185000,
            source: '',
            origin: CandidateOrigin.extension,
          ),
        ],
        favoriteArtists: const ['Kensuke Ushio'],
      );

      final mockHttp = MockClient((request) async {
        final path = request.url.path;
        if (request.url.host == 'itunes.apple.com' && path == '/search') {
          return http.Response(
            jsonEncode({
              'results': [
                {
                  'wrapperType': 'track',
                  'trackId': 901,
                  'trackName': 'Devilman No Uta',
                  'artistId': 11,
                  'artistName': 'Kensuke Ushio',
                  'collectionId': 200,
                  'collectionName': 'DEVILMAN crybaby OST',
                  'primaryGenreName': 'Soundtrack',
                  'trackTimeMillis': 180000,
                },
                {
                  'wrapperType': 'track',
                  'trackId': 902,
                  'trackName': 'Calm Blocked Artist Song',
                  'artistId': 12,
                  'artistName': 'BlockedComposer',
                  'collectionId': 201,
                  'collectionName': 'Calm OST',
                  'primaryGenreName': 'Soundtrack',
                  'trackTimeMillis': 160000,
                },
                {
                  'wrapperType': 'track',
                  'trackId': 903,
                  'trackName': 'in the sea',
                  'artistId': 11,
                  'artistName': 'Kensuke Ushio',
                  'collectionId': 202,
                  'collectionName': 'Chainsaw Man: Reze Arc OST',
                  'primaryGenreName': 'Soundtrack',
                  'trackTimeMillis': 152000,
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'data': const <Object?>[]}), 200);
      });

      final brain = SmartShuffleBrain(
        graphSource: DeezerListenBrainzSource(client: mockHttp),
        tasteProfiler: profiler,
      );

      final picks = await brain.pickNextTracks(
        currentTrack: const SmartShuffleCandidate(
          id: 'seed-pool',
          title: 'in the pool',
          artist: 'Kensuke Ushio',
          album: 'Chainsaw Man - The Movie: Reze Arc',
          genre: 'Soundtrack',
          durationMs: 155000,
          source: 'temp:pool',
          origin: CandidateOrigin.extension,
        ),
        recentHistory: const [],
        upcomingQueue: const [],
        config: const SmartShuffleConfig(
          discoveryLevel: 0.35,
          prioritizeLovedTracks: true,
          customSeedPreferences: ['in the sea'],
          blockedArtists: ['BlockedComposer'],
        ),
        count: 6,
      );

      expect(
        picks.any((p) => p.artist == 'BlockedComposer'),
        isFalse,
      );
      expect(
        picks.any((p) => p.title == 'Unrelated Banger'),
        isFalse,
      );
      final lovedMatch = picks.firstWhere(
        (p) => p.title == 'the city mouse and the country mouse',
      );
      final devilman = picks.firstWhere((p) => p.title == 'Devilman No Uta');
      expect(lovedMatch.score, greaterThan(devilman.score));

      // Consecutive quick skips suppress guest artist cleanly when not anchor.
      final pivoted = await brain.pickNextTracks(
        currentTrack: const SmartShuffleCandidate(
          id: 'seed-pool',
          title: 'in the pool',
          artist: 'Anchor Composer',
          album: 'Calm Anime OST',
          genre: 'Soundtrack',
          durationMs: 155000,
          source: 'temp:pool',
          origin: CandidateOrigin.extension,
        ),
        recentHistory: const [],
        upcomingQueue: const [],
        config: const SmartShuffleConfig(discoveryLevel: 0.5),
        count: 5,
        sessionSuppressedArtists: const {'kensuke ushio'},
      );
      final suppressedTrack = pivoted.firstWhere((p) => p.artist == 'Kensuke Ushio');
      expect(suppressedTrack.score, lessThan(0.5));
    });

    test('persists verification-muted extensions across restarts and clears on cooldown reset', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'smart_shuffle_verification_muted_v1': <String>['apple-music', 'deezer'],
      });
      final resolver = MornyeTrackResolver(
        preferences: SharedPreferences.getInstance,
        getInstalledExtensions: () async => const <Map<String, dynamic>>[],
      );
      await resolver.ensureMutedLoaded();
      expect(
        resolver.verificationBlockedExtensions,
        containsAll(<String>['apple-music', 'deezer']),
      );

      resolver.clearVerificationCooldown('deezer');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(resolver.verificationBlockedExtensions, isNot(contains('deezer')));

      final secondResolver = MornyeTrackResolver(
        preferences: SharedPreferences.getInstance,
      );
      await secondResolver.ensureMutedLoaded();
      expect(secondResolver.verificationBlockedExtensions, ['apple-music']);
    });

    test('rapid skips use ranked reserve for 2-by-2 downloads without leaking in-flight lock', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final brain = _StubSmartShuffleBrain();
      final cache = _FakeTempCache();
      final resolver = _FakeResolver(tempDir);
      final coordinator = SmartShuffleCoordinator(
        cache: cache,
        resolver: resolver,
        prefetcher: SmartShufflePrefetcher(cache: cache, resolver: resolver),
        tasteProfiler: createProfiler(),
        brain: brain,
        runtime: MusicPlayerRuntime(),
        preferences: SharedPreferences.getInstance,
      );

      await coordinator.updateConfig(
        const SmartShuffleConfig(
          mode: SmartShuffleMode.smartShuffle,
          prefetchAheadCount: 6,
          prefetchThreshold: 0.05,
        ),
      );

      final enqueued = <PlayableMedia>[];
      const seed = PlayableMedia(
        id: 'seed-1',
        source: '/tmp/seed.flac',
        title: 'Seed Song',
        artist: 'Anchor Artist',
        album: 'Anchor Album',
      );

      coordinator.onActiveTrackChanged(seed, const []);
      // Start first fill while holding resolver briefly to simulate in-flight download.
      resolver.holdGate = Completer<void>();
      coordinator.onPlaybackPosition(
        current: seed,
        position: const Duration(seconds: 20),
        duration: const Duration(minutes: 3),
        recent: const [],
        upcoming: const [],
        onEnqueue: (items) async => enqueued.addAll(items),
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));

      // Skip while previous turn is still mid-download (must NOT wedge future fills!).
      coordinator.onActiveTrackChanged(
        const PlayableMedia(
          id: 'track-2',
          source: '/tmp/t2.flac',
          title: 'Picked 1',
          artist: 'Anchor Artist',
          album: 'Mix',
          smartShuffle: true,
        ),
        const [],
      );
      resolver.holdGate?.complete();
      resolver.holdGate = null;
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(enqueued.length, greaterThanOrEqualTo(6));
      expect(brain.callCount, 1);

      // Next skip pops 2 more immediately from _rankedReserve (no extra brain call!).
      final remaining5 = enqueued.skip(1).toList();
      enqueued.clear();
      coordinator.onPlaybackPosition(
        current: const PlayableMedia(
          id: 'track-next',
          source: '/tmp/tnext.flac',
          title: 'Next Up',
          artist: 'Anchor Artist',
          album: 'Mix',
          smartShuffle: true,
        ),
        position: const Duration(seconds: 15),
        duration: const Duration(minutes: 3),
        recent: const [],
        upcoming: remaining5,
        onEnqueue: (items) async => enqueued.addAll(items),
      );
      await Future<void>.delayed(const Duration(milliseconds: 120));

      expect(enqueued.length, 2);
      expect(brain.callCount, 1);
      await cache.dispose();
    });

    test('TempTrackCache normalizes container extensions from magic bytes and rejects fake sync/HTML noise', () async {
      final cache = TempTrackCache(cacheDirectory: tempDir);
      await cache.initialize(const SmartShuffleConfig());

      final noise = File('${tempDir.path}/noise.mp3');
      await noise.writeAsBytes(<int>[0xFF, 0xE0, 0x00, 0x00, ...List<int>.filled(4100, 0x55)]);
      expect(await TempTrackCache.isValidPlayableAudioFile(noise), isFalse);

      final m3u8 = File('${tempDir.path}/playlist.m4a');
      await m3u8.writeAsBytes(
        <int>[...utf8.encode('  #EXTM3U\n#EXTINF:10,\nseg.ts'), ...List<int>.filled(4100, 0x20)],
      );
      expect(await TempTrackCache.isValidPlayableAudioFile(m3u8), isFalse);

      final misnamedMp4 = File('${tempDir.path}/staged_wrong.opus');
      await misnamedMp4.writeAsBytes(<int>[
        0x00, 0x00, 0x00, 0x20, 0x66, 0x74, 0x79, 0x70, 0x4D, 0x34, 0x41, 0x20,
        ...List<int>.filled(4100, 0),
      ]);
      final cachedMp4 = await cache.registerTempFile(
        trackKey: 'track-mp4',
        tempFilePath: misnamedMp4.path,
      );
      expect(cachedMp4, endsWith('.m4a'));

      final oggOpus = File('${tempDir.path}/staged.audio');
      await oggOpus.writeAsBytes(<int>[
        0x4F, 0x67, 0x67, 0x53, 0x00, 0x02, 0x00, 0x00,
        ...List<int>.filled(20, 0),
        ...utf8.encode('OpusHead'),
        ...List<int>.filled(4100, 0),
      ]);
      final cachedOpus = await cache.registerTempFile(
        trackKey: 'track-opus',
        tempFilePath: oggOpus.path,
      );
      expect(cachedOpus, endsWith('.opus'));
      await Future<void>.delayed(const Duration(milliseconds: 250));
    });

    test('recoverUnplayableSource evicts corrupt cache, skips failed provider|quality, and prefers compressed backup', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final cache = TempTrackCache(cacheDirectory: Directory('${tempDir.path}/cache'));
      await cache.initialize(const SmartShuffleConfig());

      final attemptCalls = <({String service, String quality})>[];
      final resolver = MornyeTrackResolver(
        preferences: SharedPreferences.getInstance,
        temporaryDirectory: () async => tempDir,
        searchLibrary: ({
          required query,
          required kind,
          required includeLocal,
          limit = 40,
          offset = 0,
        }) async => const [],
        getNetworkConnections: () async => const [],
        searchMetadataProviders: (
          query, {
          int limit = 20,
          bool includeExtensions = true,
        }) async => <Map<String, dynamic>>[
          {
            'id': '100',
            'name': 'One More Hour',
            'artists': 'Tame Impala',
            'album_name': 'The Slow Rush',
            'source': 'ext-b',
            'duration_ms': 433000,
          },
        ],
        acquireDownloadDirectory: (path) async => '',
        releaseDownloadDirectory: (_) async {},
        clearItemProgress: (_) async {},
        getInstalledExtensions: () async => <Map<String, dynamic>>[
          {
            'id': 'ext-a',
            'display_name': 'Ext A',
            'enabled': true,
            'has_download_provider': true,
            'quality_options': [
              {'id': 'LOSSLESS', 'label': 'FLAC'},
              {'id': 'OPUS_320', 'label': 'OPUS'},
            ],
          },
          {
            'id': 'ext-b',
            'display_name': 'Ext B',
            'enabled': true,
            'has_download_provider': true,
            'quality_options': [
              {'id': 'OPUS_320', 'label': 'OPUS'},
              {'id': 'LOSSLESS', 'label': 'FLAC'},
            ],
          },
        ],
        downloadByStrategy: ({
          required payload,
          useExtensions,
          useFallback,
        }) async {
          attemptCalls.add((
            service: payload.downloadProvider,
            quality: payload.quality,
          ));
          final staged = File(
            '${payload.outputDir}/out_${payload.downloadProvider}_${payload.quality}.flac',
          );
          await staged.parent.create(recursive: true);
          await staged.writeAsBytes(
            <int>[0x66, 0x4C, 0x61, 0x43, ...List<int>.filled(4100, 0)],
          );
          return <String, dynamic>{
            'success': true,
            'file_path': staged.path,
          };
        },
      );

      final coordinator = SmartShuffleCoordinator(
        cache: cache,
        resolver: resolver,
        prefetcher: SmartShufflePrefetcher(cache: cache, resolver: resolver),
        tasteProfiler: createProfiler(),
        runtime: MusicPlayerRuntime(),
        preferences: SharedPreferences.getInstance,
      );

      const cand = SmartShuffleCandidate(
        id: 'ext-a:100',
        title: 'One More Hour',
        artist: 'Tame Impala',
        album: 'The Slow Rush',
        source: '',
        origin: CandidateOrigin.extension,
        extensionId: 'ext-a',
        providerTrackId: '100',
      );
      final firstPath = await resolver.resolvePlayableSource(
        candidate: cand,
        cache: cache,
        config: const SmartShuffleConfig(),
      );
      expect(firstPath, isNotNull);
      expect(await File(firstPath!).exists(), isTrue);

      final recovered = await coordinator.recoverUnplayableSource(
        PlayableMedia(
          id: cand.id,
          source: 'smart_shuffle:${cand.trackKey}',
          title: cand.title,
          artist: cand.artist,
          album: cand.album,
        ),
        firstPath,
      );
      expect(recovered, isNotNull);
      expect(recovered, isNot(equals(firstPath)));
      expect(await File(firstPath).exists(), isFalse);
      expect(
        attemptCalls.where((c) => c.service == 'ext-a' && c.quality == 'LOSSLESS').length,
        1,
      );
      expect(
        attemptCalls.any((c) => c.service == 'ext-b' && c.quality == 'OPUS_320'),
        isTrue,
      );
      await cache.clearAll();
      await Future<void>.delayed(const Duration(milliseconds: 250));
    });
  });

  group('Smart Shuffle runtime hardening', () {
    test('rejects EXISTS: path outside staging and preserves non-cache backup files', () async {
      final cacheDir = Directory('${tempDir.path}/smart_shuffle_cache');
      final backupDir = Directory('${tempDir.path}/smart_shuffle_cache_backup');
      await cacheDir.create(recursive: true);
      await backupDir.create(recursive: true);
      final outsideFile = File('${backupDir.path}/important.flac');
      await outsideFile.writeAsBytes(
        <int>[0x66, 0x4C, 0x61, 0x43, ...List<int>.filled(4100, 1)],
      );

      final cache = TempTrackCache(cacheDirectory: cacheDir);
      await cache.initialize(const SmartShuffleConfig());
      await expectLater(
        cache.registerTempFile(
          trackKey: 'evil',
          tempFilePath: outsideFile.path,
          allowedRoot: '${cacheDir.path}/staging',
        ),
        throwsA(isA<FileSystemException>()),
      );

      final resolver = MornyeTrackResolver(
        searchLibrary: ({
          required query,
          required kind,
          required includeLocal,
          limit = 40,
          offset = 0,
        }) async => const [],
        getInstalledExtensions: () async => [
          {
            'id': 'ext-a',
            'displayName': 'Ext A',
            'enabled': true,
            'hasDownloadProvider': true,
            'qualityOptions': [
              {'id': 'LOSSLESS', 'label': 'FLAC'},
            ],
          },
        ],
        downloadByStrategy: ({
          required payload,
          useExtensions,
          useFallback,
        }) async => {
          'success': true,
          'file_path': 'EXISTS:${outsideFile.path}',
          'format': 'flac',
        },
        acquireDownloadDirectory: (path) async => path,
        releaseDownloadDirectory: (_) async {},
        clearItemProgress: (_) async {},
        cancelDownload: (_) async {},
        temporaryDirectory: () async => tempDir,
      );

      final resolved = await resolver.resolvePlayableSource(
        candidate: const SmartShuffleCandidate(
          id: 't1',
          title: 'Song',
          artist: 'Artist',
          album: 'Album',
          source: 'extension://ext-a/t1',
          origin: CandidateOrigin.extension,
          extensionId: 'ext-a',
          providerTrackId: 't1',
        ),
        cache: cache,
        config: const SmartShuffleConfig(allowRemoteDiscovery: true),
      );
      expect(resolved, isNull);

      final coordinator = SmartShuffleCoordinator(
        cache: cache,
        resolver: resolver,
        brain: _StubSmartShuffleBrain(),
        preferences: () async {
          SharedPreferences.setMockInitialValues(<String, Object>{});
          return SharedPreferences.getInstance();
        },
      );
      await coordinator.initialize();
      expect(coordinator.isTempCachedSourcePath(outsideFile.path), isFalse);
      await coordinator.recoverUnplayableSource(
        PlayableMedia(
          id: 't1',
          source: outsideFile.path,
          title: 'Song',
          artist: 'Artist',
          album: 'Album',
        ),
        outsideFile.path,
      );
      expect(await outsideFile.exists(), isTrue);
      coordinator.dispose();
    });

    test('updateLimits preserves active staging and in-flight .part files', () async {
      final cacheDir = Directory('${tempDir.path}/cache_limits');
      final cache = TempTrackCache(cacheDirectory: cacheDir);
      await cache.initialize(const SmartShuffleConfig());

      final staging = await cache.stagingDirectory();
      final stagedFile = File('${staging.path}/active.tmp');
      await stagedFile.writeAsString('in-flight');
      final partFile = File('${cacheDir.path}/download.part');
      await partFile.writeAsString('partial');

      await cache.updateLimits(
        const SmartShuffleConfig(maxCacheBytes: 300 * 1024 * 1024),
      );

      expect(await stagedFile.exists(), isTrue);
      expect(await partFile.exists(), isTrue);
    });

    test('rejects truncated HTTP downloads and invalid audio headers', () async {
      final cacheDir = Directory('${tempDir.path}/cache_http');
      final client = MockClient.streaming((request, _) async {
        final body = Stream<List<int>>.fromIterable([
          <int>[0x66, 0x4C, 0x61, 0x43, ...List<int>.filled(5000, 0)],
        ]);
        return http.StreamedResponse(
          body,
          200,
          contentLength: 10000, // advertised length larger than body
          headers: const {'content-type': 'audio/flac'},
        );
      });
      final cache = TempTrackCache(
        cacheDirectory: cacheDir,
        httpClient: client,
      );
      await cache.initialize(const SmartShuffleConfig());
      await expectLater(
        cache.cacheTrack(
          trackKey: 'trunc',
          sourcePathOrUrl: 'https://example.com/track.flac',
        ),
        throwsA(isA<HttpException>()),
      );

      final utf16File = File('${tempDir.path}/utf16.mp3');
      await utf16File.writeAsBytes(
        <int>[0xFF, 0xFE, 0x00, 0x00, ...List<int>.filled(4100, 0)],
      );
      expect(await TempTrackCache.sniffNormalizedExtension(utf16File), isNull);

      final noiseFile = File('${tempDir.path}/noise.mp3');
      await noiseFile.writeAsBytes(
        <int>[0xFF, 0xFF, 0xFF, 0xFF, ...List<int>.filled(4100, 0)],
      );
      expect(await TempTrackCache.sniffNormalizedExtension(noiseFile), isNull);

      final heicFile = File('${tempDir.path}/photo.m4a');
      await heicFile.writeAsBytes(<int>[
        0x00, 0x00, 0x00, 0x18,
        0x66, 0x74, 0x79, 0x70, // ftyp
        0x68, 0x65, 0x69, 0x63, // heic
        ...List<int>.filled(4100, 0),
      ]);
      expect(await TempTrackCache.sniffNormalizedExtension(heicFile), isNull);
    });

    test('CV stripping matches voice actor and not-found does not degrade providers', () async {
      final cacheDir = Directory('${tempDir.path}/cache_cv');
      final cache = TempTrackCache(cacheDirectory: cacheDir);
      await cache.initialize(const SmartShuffleConfig());
      final triedProviders = <String>[];

      final resolver = MornyeTrackResolver(
        searchLibrary: ({
          required query,
          required kind,
          required includeLocal,
          limit = 40,
          offset = 0,
        }) async => const [],
        getInstalledExtensions: () async => [
          {
            'id': 'main-ext',
            'display_name': 'Main Ext',
            'enabled': true,
            'has_download_provider': true,
            'has_metadata_provider': true,
            'quality_options': [
              {'id': 'LOSSLESS', 'label': 'FLAC'},
            ],
          },
        ],
        searchMetadataProviders: (query, {limit = 20, includeExtensions = true}) async => [
          {
            'id': 'hit-1',
            'name': '儚いキスで終わらせて',
            'artists': '日笠陽子',
            'album_name': 'Single',
            'source': 'main-ext',
          },
        ],
        downloadByStrategy: ({
          required payload,
          useExtensions,
          useFallback,
        }) async {
          triedProviders.add(payload.service);
          return {
            'success': false,
            'error_type': 'not_found',
            'error': 'Track not found on provider',
          };
        },
        acquireDownloadDirectory: (path) async => path,
        releaseDownloadDirectory: (_) async {},
        clearItemProgress: (_) async {},
        cancelDownload: (_) async {},
        temporaryDirectory: () async => tempDir,
        preferences: () async {
          SharedPreferences.setMockInitialValues(<String, Object>{});
          return SharedPreferences.getInstance();
        },
      );

      // Run 5 separate "not found" resolutions on the same provider — it must
      // NOT be degraded or skipped.
      for (var i = 0; i < 5; i++) {
        await resolver.resolvePlayableSource(
          candidate: SmartShuffleCandidate(
            id: 'cv-$i',
            title: '儚いキスで終わらせて',
            artist: '橘陽菜(CV:日笠陽子)',
            album: 'Single',
            source: 'extension://main-ext/cv-$i',
            origin: CandidateOrigin.extension,
            extensionId: 'main-ext',
            providerTrackId: 'cv-$i',
          ),
          cache: cache,
          config: const SmartShuffleConfig(allowRemoteDiscovery: true),
        );
      }
      expect(triedProviders.length, 5);
    });

    test('raceFastest loser does not overwrite or delete winning cached file', () async {
      final cacheDir = Directory('${tempDir.path}/cache_race');
      final cache = TempTrackCache(cacheDirectory: cacheDir);
      await cache.initialize(const SmartShuffleConfig());
      final slowRelease = Completer<void>();

      final resolver = MornyeTrackResolver(
        searchLibrary: ({
          required query,
          required kind,
          required includeLocal,
          limit = 40,
          offset = 0,
        }) async => const [],
        getInstalledExtensions: () async => [
          {
            'id': 'fast-ext',
            'display_name': 'Fast',
            'enabled': true,
            'has_download_provider': true,
            'quality_options': [
              {'id': 'LOSSLESS', 'label': 'FLAC'},
            ],
          },
          {
            'id': 'slow-ext',
            'display_name': 'Slow',
            'enabled': true,
            'has_download_provider': true,
            'quality_options': [
              {'id': 'LOSSLESS', 'label': 'FLAC'},
            ],
          },
        ],
        downloadByStrategy: ({
          required payload,
          useExtensions,
          useFallback,
        }) async {
          final file = File('${payload.outputDir}/smart_shuffle_track.flac');
          if (payload.service == 'slow-ext') {
            await slowRelease.future;
          }
          await file.writeAsBytes(
            <int>[
              0x66,
              0x4C,
              0x61,
              0x43,
              ...List<int>.filled(4100, payload.service == 'fast-ext' ? 7 : 9),
            ],
          );
          return {'success': true, 'file_path': file.path, 'format': 'flac'};
        },
        acquireDownloadDirectory: (path) async => path,
        releaseDownloadDirectory: (_) async {},
        clearItemProgress: (_) async {},
        cancelDownload: (_) async {},
        temporaryDirectory: () async => tempDir,
        preferences: () async {
          SharedPreferences.setMockInitialValues(<String, Object>{});
          return SharedPreferences.getInstance();
        },
      );

      final winner = await resolver.resolvePlayableSource(
        candidate: const SmartShuffleCandidate(
          id: 'race-1',
          title: 'Race Track',
          artist: 'Artist',
          album: 'Album',
          source: 'extension://fast-ext/race-1',
          origin: CandidateOrigin.extension,
          extensionId: 'fast-ext',
          providerTrackId: 'race-1',
        ),
        cache: cache,
        config: const SmartShuffleConfig(allowRemoteDiscovery: true),
        raceFastest: true,
      );
      expect(winner, isNotNull);
      final winnerBytes = await File(winner!).readAsBytes();
      expect(winnerBytes[4], 7);

      slowRelease.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await File(winner).exists(), isTrue);
      expect((await File(winner).readAsBytes())[4], 7);
    });

    test('updateConfig serializes concurrent writes', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final coordinator = SmartShuffleCoordinator(
        cache: TempTrackCache(cacheDirectory: Directory('${tempDir.path}/cfg_cache')),
        resolver: _FakeResolver(tempDir),
        brain: _StubSmartShuffleBrain(),
        preferences: SharedPreferences.getInstance,
      );
      await coordinator.initialize();
      await Future.wait([
        coordinator.updateConfig(
          coordinator.config.copyWith(aiModel: 'model-1'),
        ),
        coordinator.updateConfig(
          coordinator.config.copyWith(aiModel: 'model-2'),
        ),
        coordinator.updateConfig(
          coordinator.config.copyWith(aiModel: 'model-3'),
        ),
      ]);
      final prefs = await SharedPreferences.getInstance();
      final decoded = jsonDecode(prefs.getString('smart_shuffle_config_v1')!)
          as Map<String, dynamic>;
      expect(decoded['aiModel'], 'model-3');
      coordinator.dispose();
    });
  });
}

class _StubSmartShuffleBrain extends SmartShuffleBrain {
  int callCount = 0;

  @override
  Future<List<SmartShuffleCandidate>> pickNextTracks({
    required SmartShuffleCandidate? currentTrack,
    required List<SmartShuffleCandidate> recentHistory,
    required List<SmartShuffleCandidate> upcomingQueue,
    required SmartShuffleConfig config,
    int count = 5,
    String vibeSteering = '',
    Set<String> sessionSuppressedArtists = const <String>{},
    List<SmartShuffleCandidate> recentSkipped = const <SmartShuffleCandidate>[],
  }) async {
    callCount++;
    return [
      for (var i = 1; i <= 18; i++)
        SmartShuffleCandidate(
          id: 'cand-$callCount-$i',
          title: 'Candidate $callCount-$i',
          artist: 'Artist $i',
          album: 'Album $i',
          source: 'ext:cand-$callCount-$i',
          origin: CandidateOrigin.extension,
          score: 1.0 - (i * 0.02),
        ),
    ];
  }
}

class _FakeTempCache implements TempTrackCacheInterface {
  final _controller = StreamController<TempCacheStats>.broadcast();
  final Map<String, String> _paths = <String, String>{};

  @override
  Future<void> initialize(SmartShuffleConfig config) async {}

  @override
  Future<String?> getCachedPath(String trackKey) async => _paths[trackKey];

  @override
  Future<String> cacheTrack({
    required String trackKey,
    required String sourcePathOrUrl,
    Map<String, String> headers = const <String, String>{},
    String? fileExtension,
  }) async {
    _paths[trackKey] = sourcePathOrUrl;
    return sourcePathOrUrl;
  }

  @override
  Future<String> registerTempFile({
    required String trackKey,
    required String tempFilePath,
  }) async {
    _paths[trackKey] = tempFilePath;
    return tempFilePath;
  }

  @override
  Future<void> touch(String trackKey) async {}

  @override
  Future<void> pin(String trackKey) async {}

  @override
  Future<void> unpin(String trackKey) async {}

  @override
  Future<int> enforceBudget({int? maxBytes, int? softMarginBytes}) async => 0;

  @override
  Future<void> remove(String trackKey) async => _paths.remove(trackKey);

  @override
  Future<void> clearAll() async => _paths.clear();

  @override
  Future<TempCacheStats> getStats() async => const TempCacheStats(
    usedBytes: 0,
    maxBytes: SmartShuffleConfig.defaultMaxCacheBytes,
    cachedTrackCount: 0,
  );

  @override
  Stream<TempCacheStats> get statsStream => _controller.stream;

  Future<void> dispose() => _controller.close();
}

class _FakeResolver implements MornyeTrackResolverBridge {
  _FakeResolver(this.dir);

  final Directory dir;
  Completer<void>? holdGate;

  @override
  Future<List<SmartShuffleCandidate>> queryLocalLibrary({
    String? query,
    String? artist,
    String? genre,
    int limit = 40,
    int offset = 0,
  }) async => const <SmartShuffleCandidate>[];

  @override
  Future<List<SmartShuffleCandidate>> queryNetworkServers({
    required String query,
    int limit = 25,
  }) async => const <SmartShuffleCandidate>[];

  @override
  Future<List<SmartShuffleCandidate>> searchExtensions({
    required String query,
    int limit = 20,
  }) async => const <SmartShuffleCandidate>[];

  @override
  Future<List<SmartShuffleCandidate>> getRelatedFromExtensions({
    required List<SmartShuffleCandidate> seeds,
    int limit = 25,
  }) async => const <SmartShuffleCandidate>[];

  @override
  Future<String?> resolvePlayableSource({
    required SmartShuffleCandidate candidate,
    required TempTrackCacheInterface cache,
    required SmartShuffleConfig config,
    bool raceFastest = false,
    bool preferCompressedFallback = false,
    Set<String> excludedAttemptKeys = const <String>{},
    bool Function()? isCancelled,
  }) async {
    if (holdGate != null) {
      await holdGate!.future;
    }
    final file = File('${dir.path}/${candidate.id}.flac');
    if (!await file.exists()) {
      // Valid fLaC header (>= 4096 bytes) so TempTrackCache validates it.
      await file.writeAsBytes(
        <int>[0x66, 0x4C, 0x61, 0x43, ...List<int>.filled(4100, 0)],
      );
    }
    return file.path;
  }

  @override
  Future<void> prefetchCandidate({
    required SmartShuffleCandidate candidate,
    required TempTrackCacheInterface cache,
    required SmartShuffleConfig config,
  }) async {}

  @override
  void cancelBackgroundDownloads() {}
}
