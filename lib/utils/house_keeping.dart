import 'dart:io';

import 'package:get/get.dart';
import '/models/media_Item_builder.dart';
import '/ui/screens/Library/library_controller.dart';
import 'package:hive/hive.dart';
import 'package:path_provider/path_provider.dart';
import '../services/app_storage_service.dart';
import '../services/utils.dart';
import '../services/smart_audio_cache_manager.dart';
import 'helper.dart';

void startHouseKeeping() {
  removeExpiredSongsUrlFromDb();
  SmartAudioCacheManager().runEvictionPolicy();
}

Future<void> removeExpiredSongsUrlFromDb() async {
  try {
    if (!Hive.isBoxOpen("SongsUrlCache")) return;
    final songsUrlCacheBox = Hive.box("SongsUrlCache");
    final songsUrlCacheKeysList =
        songsUrlCacheBox.keys.whereType<String>().toList();
    for (var i = 0; i < songsUrlCacheKeysList.length; i++) {
      final songUrlKey = songsUrlCacheKeysList[i];
      try {
        final rawData = songsUrlCacheBox.get(songUrlKey);
        if (rawData == null) {
          await songsUrlCacheBox.delete(songUrlKey);
          continue;
        }

        String? testUrl;
        if (rawData is Map) {
          testUrl = (rawData['highQualityAudio']?['url'] ??
                  rawData['lowQualityAudio']?['url'])
              ?.toString();
        } else if (rawData is List && rawData.length > 1 && rawData[1] is Map) {
          testUrl = (rawData[1]['url'])?.toString();
        } else if (rawData is String) {
          testUrl = rawData;
        }

        if (testUrl == null || testUrl.isEmpty || isExpired(url: testUrl)) {
          await songsUrlCacheBox.delete(songUrlKey);
        }
      } catch (entryErr) {
        // Corrupted entry: delete it
        await songsUrlCacheBox.delete(songUrlKey);
      }
    }
  } catch (e) {
    printERROR("Error in removeExpiredSongsUrlFromDb: $e");
  } finally {
    removeDeletedOfflineSongsFromDb();
  }
}

Future<void> removeDeletedOfflineSongsFromDb() async {
  final supportDir = (await getApplicationSupportDirectory()).path;
  try {
    final songDownloadsBox = Hive.box("SongDownloads");
    final downloadedSongs = songDownloadsBox.values.toList();
    final LibrarySongsController librarySongsController =
        Get.find<LibrarySongsController>();
    for (var i = 0; i < downloadedSongs.length; i++) {
      final songKey = downloadedSongs[i]['videoId'];
      final songUrl = downloadedSongs[i]['url'] as String?;
      if (songUrl == null) continue;

      if (await File(songUrl).exists() == false) {
        // Check alternate locations before deleting (handles external <-> internal storage switch)
        final fileName = songUrl.split('/').last.split('\\').last;
        final altExt = File("${AppStorageService.externalMusicFolder}/$fileName");
        final altInt = File("$supportDir/Music/$fileName");

        if (await altExt.exists()) {
          downloadedSongs[i]['url'] = altExt.path;
          if (downloadedSongs[i]['streamInfo'] != null &&
              downloadedSongs[i]['streamInfo'] is List &&
              (downloadedSongs[i]['streamInfo'] as List).length > 1) {
            downloadedSongs[i]['streamInfo'][1]['url'] = altExt.path;
          }
          await songDownloadsBox.put(songKey, downloadedSongs[i]);
          continue;
        } else if (await altInt.exists()) {
          downloadedSongs[i]['url'] = altInt.path;
          if (downloadedSongs[i]['streamInfo'] != null &&
              downloadedSongs[i]['streamInfo'] is List &&
              (downloadedSongs[i]['streamInfo'] as List).length > 1) {
            downloadedSongs[i]['streamInfo'][1]['url'] = altInt.path;
          }
          await songDownloadsBox.put(songKey, downloadedSongs[i]);
          continue;
        }

        // Truly deleted from all known storage locations
        await songDownloadsBox.delete(songKey);
        await librarySongsController.removeSong(
            MediaItemBuilder.fromJson(downloadedSongs[i]), true);
        final thumbNailPath = "$supportDir/thumbnails/$songKey.png";
        if (await File(thumbNailPath).exists()) {
          await File(thumbNailPath).delete();
        }
      }
    }
  } catch (e) {
    printERROR("Error in removeDeletedOfflineSongsFromDb: $e");
  }
}
