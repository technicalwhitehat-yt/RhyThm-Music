import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';
import 'package:hive/hive.dart';

import '/models/media_Item_builder.dart';
import '/ui/player/player_controller.dart';
import '../../../utils/update_check_flag_file.dart';
import '../../../utils/helper.dart';
import '/models/album.dart';
import '/models/playlist.dart';
import '/models/quick_picks.dart';
import '/services/music_service.dart';
import '../Settings/settings_screen_controller.dart';
import '/ui/widgets/new_version_dialog.dart';
import '/ui/widgets/battery_optimization_dialog.dart';
import '/services/update_service.dart';
import '/services/permission_service.dart';
import '/services/app_storage_service.dart';
import '/services/smart_audio_cache_manager.dart';
import '../Library/library_controller.dart';

class HomeScreenController extends GetxController {
  final MusicServices _musicServices = Get.find<MusicServices>();
  final isContentFetched = false.obs;
  final isOfflineMode = false.obs;
  final tabIndex = 0.obs;
  final networkError = false.obs;
  final quickPicks = QuickPicks([]).obs;
  final middleContent = [].obs;
  final fixedContent = [].obs;
  final showVersionDialog = true.obs;
  //isHomeScreenOnTop var only useful if bottom nav enabled
  final isHomeSreenOnTop = true.obs;
  final List<ScrollController> contentScrollControllers = [];
  bool reverseAnimationtransiton = false;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  StreamSubscription<BoxEvent>? _songsCacheWatchSub;
  QuickPicks? _onlineQuickPicks;
  List _onlineMiddleContent = [];
  List _onlineFixedContent = [];
  bool _hasLoadedOnlineContent = false;

  @override
  onInit() {
    super.onInit();
    _initOfflineConnectivityListener();
    loadContent();
    if (updateCheckFlag) _checkNewVersion();
  }

  void _initOfflineConnectivityListener() {
    try {
      Connectivity().checkConnectivity().then((results) {
        if (!isClosed) handleConnectivityChange(results);
      }).catchError((_) {});
      _connectivitySub = Connectivity().onConnectivityChanged.listen(
        (results) {
          if (!isClosed) handleConnectivityChange(results);
        },
        onError: (_) {},
      );
      if (Hive.isBoxOpen('SongsCache')) {
        _songsCacheWatchSub = Hive.box('SongsCache').watch().listen((_) {
          if (!isClosed && isOfflineMode.isTrue) {
            switchToOfflineHome();
          }
        });
      }
    } catch (_) {}
  }

  static bool isResultsOffline(List<ConnectivityResult> results) {
    return results.isEmpty ||
        results.every((r) => r == ConnectivityResult.none);
  }

  Future<void> handleConnectivityChange(List<ConnectivityResult> results) async {
    final offline = isResultsOffline(results);
    if (offline) {
      if (!isOfflineMode.value) {
        await switchToOfflineHome();
      }
    } else if (isOfflineMode.value) {
      await switchBackToOnlineHome();
    }
  }

  Future<void> switchToOfflineHome() async {
    try {
      await SmartAudioCacheManager().repairSongsCacheFromMetadata();
    } catch (_) {}

    final offlineSongs = SmartAudioCacheManager().getOfflinePlayableSongs();

    final List<Playlist> offlinePlaylists = [];
    final cachedCount = Hive.isBoxOpen('SongsCache')
        ? Hive.box('SongsCache').length
        : offlineSongs.length;
    offlinePlaylists.add(
      Playlist(
        title: "cachedOrOffline".tr,
        playlistId: "SongsCache",
        thumbnailUrl: offlineSongs.isNotEmpty
            ? offlineSongs.first.artUri.toString()
            : Playlist.thumbPlaceholderUrl,
        description: "$cachedCount songs",
        isCloudPlaylist: false,
      ),
    );

    if (Hive.isBoxOpen('SongDownloads') &&
        Hive.box('SongDownloads').isNotEmpty) {
      offlinePlaylists.add(
        Playlist(
          title: "downloads".tr,
          playlistId: "SongDownloads",
          thumbnailUrl: Playlist.thumbPlaceholderUrl,
          description: "${Hive.box('SongDownloads').length} songs",
          isCloudPlaylist: false,
        ),
      );
    }

    if (Hive.isBoxOpen('LIBFAV') && Hive.box('LIBFAV').isNotEmpty) {
      offlinePlaylists.add(
        Playlist(
          title: "favorites".tr,
          playlistId: "LIBFAV",
          thumbnailUrl: Playlist.thumbPlaceholderUrl,
          isCloudPlaylist: false,
        ),
      );
    }

    if (Get.isRegistered<LibraryPlaylistsController>()) {
      final libPlsts = Get.find<LibraryPlaylistsController>().libraryPlaylists;
      for (final pl in libPlsts) {
        if (!pl.isCloudPlaylist &&
            pl.playlistId != 'SongsCache' &&
            pl.playlistId != 'SongDownloads' &&
            pl.playlistId != 'LIBFAV' &&
            pl.playlistId != 'LIBRP') {
          offlinePlaylists.add(pl);
        }
      }
    }

    quickPicks.value = QuickPicks(
      offlineSongs,
      title: "Offline • Cached Songs",
    );
    middleContent.value = [
      PlaylistContent(
        title: "Offline Playlists",
        playlistList: offlinePlaylists,
      ),
    ];
    fixedContent.value = [];
    isOfflineMode.value = true;
    networkError.value = false;
    isContentFetched.value = true;
  }

  Future<void> switchBackToOnlineHome() async {
    isOfflineMode.value = false;
    networkError.value = false;
    if (_hasLoadedOnlineContent &&
        (_onlineQuickPicks != null ||
            _onlineMiddleContent.isNotEmpty ||
            _onlineFixedContent.isNotEmpty)) {
      if (_onlineQuickPicks != null) {
        quickPicks.value = _onlineQuickPicks!;
      }
      middleContent.value = List.from(_onlineMiddleContent);
      fixedContent.value = List.from(_onlineFixedContent);
      isContentFetched.value = true;
      return;
    }
    await loadContent();
  }

  @override
  void onReady() {
    super.onReady();
    _checkExternalFoldersSilent();
    _promptBatteryOptimizationIfNeeded();
  }

  Future<void> _promptBatteryOptimizationIfNeeded() async {
    if (!GetPlatform.isAndroid) return;
    try {
      final isIgnored = await PermissionService.isBatteryOptimizationIgnored();
      if (!isIgnored) {
        // Wait 1.6s so splash overlay fade-out completes before showing popup
        await Future.delayed(const Duration(milliseconds: 1600));
        final stillNotIgnored =
            !(await PermissionService.isBatteryOptimizationIgnored());
        if (stillNotIgnored && Get.context != null && !(Get.isDialogOpen ?? false)) {
          await Get.dialog(
            const BatteryOptimizationDialog(),
            barrierDismissible: true,
          );
        }
      }
    } catch (_) {}
  }

  Future<void> _checkExternalFoldersSilent() async {
    if (!GetPlatform.isAndroid) return;
    try {
      final hasPerm = await PermissionService.isStoragePermissionGranted();
      if (hasPerm) {
        await AppStorageService.ensureExternalFoldersExist();
      }
    } catch (_) {}
  }

  Future<void> loadContent() async {
    final box = Hive.box("AppPrefs");
    final isCachedHomeScreenDataEnabled =
        box.get("cacheHomeScreenData") ?? true;
    if (isCachedHomeScreenDataEnabled) {
      final loaded = await loadContentFromDb();

      if (loaded) {
        final currTimeSecsDiff = DateTime.now().millisecondsSinceEpoch -
            (box.get("homeScreenDataTime") ??
                DateTime.now().millisecondsSinceEpoch);
        if (currTimeSecsDiff / 1000 > 3600 * 8) {
          loadContentFromNetwork(silent: true);
        }
      } else {
        loadContentFromNetwork();
      }
    } else {
      loadContentFromNetwork();
    }
  }

  Future<bool> loadContentFromDb() async {
    try {
      final homeScreenData = await Hive.openBox("homeScreenData");
      if (homeScreenData.keys.isNotEmpty) {
        final String quickPicksType =
            homeScreenData.get("quickPicksType") ?? "Quick picks";
        final List? quickPicksData = homeScreenData.get("quickPicks");
        if (quickPicksData == null || quickPicksData.isEmpty) {
          return false;
        }
        final List middleContentData =
            homeScreenData.get("middleContent") ?? [];
        final List fixedContentData = homeScreenData.get("fixedContent") ?? [];
        final loadedQuickPicks = QuickPicks(
            quickPicksData.map((e) => MediaItemBuilder.fromJson(e)).toList(),
            title: quickPicksType);
        final loadedMiddle = middleContentData
            .map((e) => e["type"] == "Album Content"
                ? AlbumContent.fromJson(e)
                : PlaylistContent.fromJson(e))
            .toList();
        final loadedFixed = fixedContentData
            .map((e) => e["type"] == "Album Content"
                ? AlbumContent.fromJson(e)
                : PlaylistContent.fromJson(e))
            .toList();

        _onlineQuickPicks = loadedQuickPicks;
        _onlineMiddleContent = List.from(loadedMiddle);
        _onlineFixedContent = List.from(loadedFixed);
        _hasLoadedOnlineContent = true;

        if (!isOfflineMode.value) {
          quickPicks.value = loadedQuickPicks;
          middleContent.value = loadedMiddle;
          fixedContent.value = loadedFixed;
          isContentFetched.value = true;
          _prewarmHomeQuickPicks();
        }
        printINFO("Loaded from offline db");
        return true;
      }
    } catch (e) {
      printERROR("Failed to load cached home data: $e");
    }
    return false;
  }

  QuickPicks? _extractQuickPicksSection(
    List<dynamic> sections, {
    List<String> preferredTitles = const ["quick picks", "song mixes"],
  }) {
    int matchIndex = sections.indexWhere((element) {
      if (element is! Map) return false;
      final title = element['title']?.toString().trim().toLowerCase() ?? "";
      final contents = element['contents'];
      return preferredTitles.contains(title) &&
          contents is List &&
          contents.whereType<MediaItem>().isNotEmpty;
    });

    if (matchIndex == -1) {
      matchIndex = sections.indexWhere((element) {
        if (element is! Map) return false;
        final contents = element['contents'];
        return contents is List && contents.whereType<MediaItem>().isNotEmpty;
      });
    }

    if (matchIndex == -1) return null;

    final section = sections.removeAt(matchIndex) as Map;
    final songs = (section["contents"] as List).whereType<MediaItem>().toList();
    if (songs.isEmpty) return null;

    final title = section["title"]?.toString().trim();
    return QuickPicks(
      songs,
      title: (title != null && title.isNotEmpty) ? title : "Quick picks",
    );
  }

  QuickPicks? _extractChartQuickPicks(
    List<dynamic> charts,
    List<dynamic> middleContentTemp, {
    required String contentType,
  }) {
    final preferred = contentType == "TR" ? "trending" : "video";
    QuickPicks? picked = _extractQuickPicksSection(
      charts,
      preferredTitles: [preferred],
    );
    middleContentTemp.addAll(charts);
    return picked;
  }

  Future<void> loadContentFromNetwork({bool silent = false}) async {
    final box = Hive.box("AppPrefs");
    final String contentType = box.get("discoverContentType") ?? "BOLI";

    networkError.value = false;
    try {
      final List middleContentTemp = [];
      final limit =
          Get.find<SettingsScreenController>().noOfHomeScreenContent.value;
      final homeFuture = _musicServices.getHome(limit: limit);

      Future<dynamic>? relatedFuture;
      if (contentType == "BOLI") {
        final songId = box.get("recentSongId");
        if (songId != null) {
          relatedFuture = _musicServices
              .getContentRelatedToSong(songId, getContentHlCode())
              .catchError((e) {
            printERROR(
                "Seems Based on last interaction content currently not available!");
            return <dynamic>[];
          });
        }
      }

      final List<dynamic> homeContentListMap =
          List<dynamic>.from(await homeFuture);

      QuickPicks? nextQuickPicks;

      if (contentType == "TR" || contentType == "TMV") {
        final preferred = contentType == "TR" ? "trending" : "top music videos";
        nextQuickPicks = _extractQuickPicksSection(
          homeContentListMap,
          preferredTitles: [preferred],
        );
        if (nextQuickPicks == null) {
          try {
            final charts = List<dynamic>.from(await _musicServices.getCharts());
            nextQuickPicks = _extractChartQuickPicks(
              charts,
              middleContentTemp,
              contentType: contentType,
            );
          } catch (e) {
            printERROR("Failed to load charts for $contentType: $e");
          }
        }
      } else if (contentType == "BOLI" && relatedFuture != null) {
        final relRaw = await relatedFuture;
        if (relRaw is List && relRaw.isNotEmpty) {
          final rel = List<dynamic>.from(relRaw);
          nextQuickPicks = _extractQuickPicksSection(rel);
          middleContentTemp.addAll(rel);
        }
      }

      nextQuickPicks ??= _extractQuickPicksSection(homeContentListMap);

      final parsedMiddle = _setContentList(middleContentTemp);
      final parsedFixed = _setContentList(homeContentListMap);

      if (nextQuickPicks == null &&
          parsedMiddle.isEmpty &&
          parsedFixed.isEmpty) {
        if (!silent && !isContentFetched.value) {
          networkError.value = true;
        }
        return;
      }

      if (nextQuickPicks != null) {
        _onlineQuickPicks = nextQuickPicks;
      }
      _onlineMiddleContent = List.from(parsedMiddle);
      _onlineFixedContent = List.from(parsedFixed);
      _hasLoadedOnlineContent = true;

      if (!isOfflineMode.value) {
        if (nextQuickPicks != null) {
          quickPicks.value = nextQuickPicks;
        }
        middleContent.value = parsedMiddle;
        fixedContent.value = parsedFixed;
        isContentFetched.value = true;
        _prewarmHomeQuickPicks();
      }

      // Persist online home snapshot even if user temporarily dipped offline while response finished
      await cachedHomeScreenData(updateAll: true, forceOnlineSnapshot: true);
      await Hive.box("AppPrefs")
          .put("homeScreenDataTime", DateTime.now().millisecondsSinceEpoch);
    } on NetworkError catch (r) {
      printERROR("Home Content not loaded due to ${r.message}");
      await Future.delayed(const Duration(seconds: 1));
      if (!silent && !isContentFetched.value) {
        await switchToOfflineHome();
      }
    } catch (e, st) {
      printERROR("Home Content failed to load: $e\n$st");
      if (!silent && !isContentFetched.value) {
        try {
          final results = await Connectivity().checkConnectivity();
          if (isResultsOffline(results)) {
            await switchToOfflineHome();
            return;
          }
        } catch (_) {}
        networkError.value = true;
      }
    }
  }

  void _prewarmHomeQuickPicks() {
    if (!Get.isRegistered<PlayerController>()) return;
    final songs = quickPicks.value.songList;
    if (songs.isEmpty) return;
    try {
      Get.find<PlayerController>()
          .prewarmSongs(songs.take(4).toList(), prefetchFirstChunk: true);
    } catch (_) {}
  }

  List _setContentList(
    List<dynamic> contents,
  ) {
    List contentTemp = [];
    for (var content in contents) {
      if (content is! Map) continue;
      final items = content["contents"];
      if (items is! List || items.isEmpty) continue;

      final playlists = items.whereType<Playlist>().toList();
      if (playlists.length >= 2) {
        contentTemp.add(PlaylistContent(
            playlistList: playlists, title: content["title"]));
        continue;
      }

      final albums = items.whereType<Album>().toList();
      if (albums.length >= 2) {
        contentTemp
            .add(AlbumContent(albumList: albums, title: content["title"]));
      }
    }
    return contentTemp;
  }

  Future<void> changeDiscoverContent(dynamic val, {String? songId}) async {
    QuickPicks? quickPicks_;
    if (val == 'QP') {
      final homeContentListMap =
          List<dynamic>.from(await _musicServices.getHome(limit: 3));
      quickPicks_ = _extractQuickPicksSection(homeContentListMap);
    } else if (val == "TMV" || val == 'TR') {
      try {
        final charts = List<dynamic>.from(await _musicServices.getCharts());
        quickPicks_ = _extractChartQuickPicks(
          charts,
          [],
          contentType: val,
        );
      } catch (e) {
        printERROR(
            "Seems ${val == "TMV" ? "Top music videos" : "Trending songs"} currently not available!");
      }
      if (quickPicks_ == null) {
        final homeContentListMap =
            List<dynamic>.from(await _musicServices.getHome(limit: 3));
        quickPicks_ = _extractQuickPicksSection(homeContentListMap);
      }
    } else {
      songId ??= Hive.box("AppPrefs").get("recentSongId");
      if (songId != null) {
        try {
          final relRaw = await _musicServices.getContentRelatedToSong(
              songId, getContentHlCode());
          if (relRaw is List && relRaw.isNotEmpty) {
            final value = List<dynamic>.from(relRaw);
            quickPicks_ = _extractQuickPicksSection(value);
            middleContent.value = _setContentList(value);
            if (quickPicks_ != null) {
              Hive.box("AppPrefs").put("recentSongId", songId);
            }
          }
        } catch (e) {
          printERROR("changeDiscoverContent BOLI error: $e");
        }
      }
    }
    if (quickPicks_ == null) return;

    quickPicks.value = quickPicks_;

    // set home content last update time
    await cachedHomeScreenData(updateQuickPicksNMiddleContent: true);
    await Hive.box("AppPrefs")
        .put("homeScreenDataTime", DateTime.now().millisecondsSinceEpoch);
  }

  String getContentHlCode() {
    const List<String> unsupportedLangIds = ["ia", "ga", "fj", "eo"];
    final userLangId =
        Get.find<SettingsScreenController>().currentAppLanguageCode.value;
    return unsupportedLangIds.contains(userLangId) ? "en" : userLangId;
  }

  void onSideBarTabSelected(int index) {
    reverseAnimationtransiton = index > tabIndex.value;
    tabIndex.value = index;
  }

  void onBottonBarTabSelected(int index) {
    reverseAnimationtransiton = index > tabIndex.value;
    tabIndex.value = index;
  }

  void _checkNewVersion() {
    showVersionDialog.value =
        Hive.box("AppPrefs").get("newVersionVisibility") ?? true;
    if (showVersionDialog.isTrue) {
      UpdateService.checkLatestRelease(
        curVer: Get.find<SettingsScreenController>().currentVersion,
      ).then((releaseInfo) {
        if (releaseInfo != null && releaseInfo.hasUpdate && Get.context != null) {
          showDialog(
            context: Get.context!,
            builder: (context) => NewVersionDialog(releaseInfo: releaseInfo),
          );
        }
      });
    }
  }

  void onChangeVersionVisibility(bool val) {
    Hive.box("AppPrefs").put("newVersionVisibility", !val);
    showVersionDialog.value = !val;
  }

  ///This is used to minimized bottom navigation bar by setting [isHomeSreenOnTop.value] to `true` and set mini player height.
  ///
  ///and applicable/useful if bottom nav enabled
  void whenHomeScreenOnTop() {
    if (Get.find<SettingsScreenController>().isBottomNavBarEnabled.isTrue) {
      final currentRoute = getCurrentRouteName();
      final isHomeOnTop = currentRoute == '/homeScreen';
      final isResultScreenOnTop = currentRoute == '/searchResultScreen';
      final playerCon = Get.find<PlayerController>();

      isHomeSreenOnTop.value = isHomeOnTop;

      // Set miniplayer height accordingly
      if (!playerCon.initFlagForPlayer) {
        if (isHomeOnTop) {
          playerCon.playerPanelMinHeight.value = 75.0;
        } else {
          Future.delayed(
              isResultScreenOnTop
                  ? const Duration(milliseconds: 300)
                  : Duration.zero, () {
            playerCon.playerPanelMinHeight.value =
                75.0 + Get.mediaQuery.viewPadding.bottom;
          });
        }
      }
    }
  }

  Future<void> cachedHomeScreenData({
    bool updateAll = false,
    bool updateQuickPicksNMiddleContent = false,
    bool forceOnlineSnapshot = false,
  }) async {
    if (isOfflineMode.value && !forceOnlineSnapshot) {
      return;
    }
    final targetQuickPicks = forceOnlineSnapshot
        ? (_onlineQuickPicks ?? quickPicks.value)
        : quickPicks.value;
    final targetMiddle =
        forceOnlineSnapshot ? _onlineMiddleContent : middleContent.toList();
    final targetFixed =
        forceOnlineSnapshot ? _onlineFixedContent : fixedContent.toList();

    if (Get.find<SettingsScreenController>().cacheHomeScreenData.isFalse ||
        targetQuickPicks.songList.isEmpty) {
      return;
    }

    final homeScreenData = Hive.isBoxOpen("homeScreenData")
        ? Hive.box("homeScreenData")
        : await Hive.openBox("homeScreenData");

    if (updateQuickPicksNMiddleContent) {
      await homeScreenData.putAll({
        "quickPicksType": targetQuickPicks.title,
        "quickPicks": _getContentDataInJson(targetQuickPicks.songList,
            isQuickPicks: true),
        "middleContent": _getContentDataInJson(targetMiddle),
      });
    } else if (updateAll) {
      await homeScreenData.putAll({
        "quickPicksType": targetQuickPicks.title,
        "quickPicks": _getContentDataInJson(targetQuickPicks.songList,
            isQuickPicks: true),
        "middleContent": _getContentDataInJson(targetMiddle),
        "fixedContent": _getContentDataInJson(targetFixed)
      });
    }

    printINFO("Saved Homescreen data data");
  }

  List<Map<String, dynamic>> _getContentDataInJson(List content,
      {bool isQuickPicks = false}) {
    if (isQuickPicks) {
      return content.toList().map((e) => MediaItemBuilder.toJson(e)).toList();
    } else {
      return content.map((e) {
        if (e.runtimeType == AlbumContent) {
          return (e as AlbumContent).toJson();
        } else {
          return (e as PlaylistContent).toJson();
        }
      }).toList();
    }
  }

  void disposeDetachedScrollControllers({bool disposeAll = false}) {
    final scrollControllersCopy = contentScrollControllers.toList();
    for (final contoller in scrollControllersCopy) {
      if (!contoller.hasClients || disposeAll) {
        contentScrollControllers.remove(contoller);
        contoller.dispose();
      }
    }
  }

  @override
  void onClose() {
    _connectivitySub?.cancel();
    _songsCacheWatchSub?.cancel();
    super.onClose();
  }

  @override
  void dispose() {
    _connectivitySub?.cancel();
    _songsCacheWatchSub?.cancel();
    disposeDetachedScrollControllers(disposeAll: true);
    super.dispose();
  }
}
