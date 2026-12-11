// ignore_for_file: must_call_super
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';
import 'package:rhythm_music/models/playlist.dart';
import 'package:rhythm_music/models/quick_picks.dart';
import 'package:rhythm_music/services/music_service.dart';
import 'package:rhythm_music/services/nav_parser.dart';
import 'package:rhythm_music/ui/screens/Home/home_screen_controller.dart';
import 'package:rhythm_music/ui/screens/Settings/settings_screen_controller.dart';

class _FakeMusicServices extends MusicServices {
  Future<dynamic> Function(int limit)? onGetHome;
  Future<List<Map<String, dynamic>>> Function()? onGetCharts;
  Future<dynamic> Function(String videoId, String hlCode)? onGetRelated;

  @override
  Future<void> init() async {}

  @override
  Future<dynamic> getHome({int limit = 4}) async {
    return await onGetHome!(limit);
  }

  @override
  Future<List<Map<String, dynamic>>> getCharts({String? countryCode}) async {
    if (onGetCharts != null) return await onGetCharts!();
    return [];
  }

  @override
  dynamic getContentRelatedToSong(String videoId, String hlCode) async {
    if (onGetRelated != null) return await onGetRelated!(videoId, hlCode);
    return [];
  }
}

class _FakeSettingsController extends SettingsScreenController {
  @override
  void onInit() {}
}

MediaItem _sampleSong(String id, String title) => MediaItem(
      id: id,
      title: title,
      artist: 'Artist $id',
      artUri: Uri.parse('https://example.com/$id.jpg'),
      extras: const {'artists': [], 'album': null, 'length': '3:00'},
    );

Playlist _samplePlaylist(String id, String title) => Playlist(
      title: title,
      playlistId: id,
      thumbnailUrl: 'https://example.com/$id.jpg',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late _FakeMusicServices fakeMusic;
  late _FakeSettingsController fakeSettings;

  setUp(() async {
    Get.testMode = true;
    tempDir = await Directory.systemTemp.createTemp('rhythm_home_test_');
    Hive.init(tempDir.path);
    await Hive.openBox('AppPrefs');
    await Hive.openBox('homeScreenData');

    fakeMusic = _FakeMusicServices();
    fakeSettings = _FakeSettingsController();
    Get.put<MusicServices>(fakeMusic);
    Get.put<SettingsScreenController>(fakeSettings);
  });

  tearDown(() async {
    Get.reset();
    await Hive.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  group('HomeScreenController & parser regression tests', () {
    test('loads Home when YouTube Music titles quick picks as "Song mixes"', () async {
      fakeMusic.onGetHome = (_) async => [
            {
              'title': 'Song mixes',
              'contents': [
                _sampleSong('v1', 'Track One'),
                _sampleSong('v2', 'Track Two'),
              ],
            },
            {
              'title': "India's biggest hits",
              'contents': [
                _samplePlaylist('PL1', 'Hit Mix 1'),
                _samplePlaylist('PL2', 'Hit Mix 2'),
              ],
            },
          ];

      final controller = HomeScreenController();
      await controller.loadContentFromNetwork();

      expect(controller.networkError.value, isFalse);
      expect(controller.isContentFetched.value, isTrue);
      expect(controller.quickPicks.value.title, equals('Song mixes'));
      expect(controller.quickPicks.value.songList.length, equals(2));
      expect(controller.fixedContent.length, equals(1));
    });

    test('TR/TMV mode falls back cleanly when charts lack MediaItem shelves', () async {
      await Hive.box('AppPrefs').put('discoverContentType', 'TR');

      fakeMusic.onGetHome = (_) async => [
            {
              'title': 'Song mixes',
              'contents': [_sampleSong('v1', 'Track One')],
            },
            {
              'title': 'Featured',
              'contents': [
                _samplePlaylist('PL1', 'Pl 1'),
                _samplePlaylist('PL2', 'Pl 2'),
              ],
            },
          ];
      fakeMusic.onGetCharts = () async => [];

      final controller = HomeScreenController();
      await controller.loadContentFromNetwork();

      expect(controller.networkError.value, isFalse);
      expect(controller.isContentFetched.value, isTrue);
      expect(controller.quickPicks.value.songList.length, equals(1));
      expect(controller.fixedContent.length, equals(1));
    });

    test('sets networkError on cold unexpected failure instead of infinite shimmer', () async {
      fakeMusic.onGetHome = (_) async => throw StateError('unexpected parse error');

      final controller = HomeScreenController();
      await controller.loadContentFromNetwork();

      expect(controller.isContentFetched.value, isFalse);
      expect(controller.networkError.value, isTrue);
    });

    test('silent refresh failure preserves already loaded cached content', () async {
      fakeMusic.onGetHome = (_) async => throw NetworkError();

      final controller = HomeScreenController();
      controller.quickPicks.value =
          QuickPicks([_sampleSong('cached1', 'Cached Track')], title: 'Quick picks');
      controller.isContentFetched.value = true;

      await controller.loadContentFromNetwork(silent: true);

      expect(controller.isContentFetched.value, isTrue);
      expect(controller.networkError.value, isFalse);
      expect(controller.quickPicks.value.songList.first.id, equals('cached1'));
    });

    test('parseMixedContent skips unsupported renderers and null items safely', () {
      final parsed = parseMixedContent([
        {'musicTastebuilderShelfRenderer': {}},
        {
          'musicCarouselShelfRenderer': {
            'header': {
              'musicCarouselShelfBasicHeaderRenderer': {
                'title': {
                  'runs': [
                    {'text': 'Mixed Shelf'}
                  ]
                }
              }
            },
            'contents': [
              {
                'musicTwoRowItemRenderer': {
                  'title': {
                    'runs': [
                      {'text': 'Watch Playlist Item'}
                    ]
                  },
                  'navigationEndpoint': {
                    'watchPlaylistEndpoint': {'playlistId': 'RD123'}
                  },
                }
              },
              {
                'unknownRenderer': {'foo': 'bar'}
              },
              {
                'musicTwoRowItemRenderer': {
                  'title': {
                    'runs': [
                      {
                        'text': 'Valid Playlist',
                        'navigationEndpoint': {
                          'browseEndpoint': {
                            'browseId': 'VLPL123',
                            'browseEndpointContextSupportedConfigs': {
                              'browseEndpointContextMusicConfig': {
                                'pageType': 'MUSIC_PAGE_TYPE_PLAYLIST'
                              }
                            }
                          }
                        }
                      }
                    ]
                  },
                  'subtitle': {
                    'runs': [
                      {'text': 'Playlist'}
                    ]
                  },
                  'thumbnailRenderer': {
                    'musicThumbnailRenderer': {
                      'thumbnail': {
                        'thumbnails': [
                          {'url': 'https://example.com/pl.jpg'}
                        ]
                      }
                    }
                  }
                }
              },
            ]
          }
        }
      ]);

      expect(parsed.length, equals(1));
      expect(parsed.first['title'], equals('Mixed Shelf'));
      expect((parsed.first['contents'] as List).length, equals(1));
      expect((parsed.first['contents'] as List).first, isA<Playlist>());
    });

    test('parseChartsItem returns empty map for unrecognized chart categories', () {
      final res = parseChartsItem({
        'musicCarouselShelfRenderer': {
          'header': {
            'musicCarouselShelfBasicHeaderRenderer': {
              'title': {
                'runs': [
                  {'text': 'Video charts'}
                ]
              }
            }
          },
          'contents': []
        }
      });

      expect(res, isEmpty);
    });
  });
}
