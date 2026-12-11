import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';

import '../../screens/Settings/settings_screen_controller.dart';
import '../../utils/theme_controller.dart';
import '../player_controller.dart';

class BackgroudImage extends StatelessWidget {
  const BackgroudImage({super.key, this.cacheHeight});

  final int? cacheHeight;

  @override
  Widget build(BuildContext context) {
    return GetX<PlayerController>(
      builder: (playerController) {
        final current = playerController.currentSong.value;
        if (current == null) return SizedBox.expand(child: Container());

        final supportDir = Get.isRegistered<SettingsScreenController>()
            ? Get.find<SettingsScreenController>().supportDirPath
            : '';
        final imgFile = supportDir.isNotEmpty
            ? File("$supportDir/thumbnails/${current.id}.png")
            : null;
        final bool hasLocalThumb =
            imgFile != null && imgFile.existsSync() && imgFile.lengthSync() > 100;

        if (hasLocalThumb) {
          if (Get.find<SettingsScreenController>().themeModetype.value ==
              ThemeType.dynamic) {
            Get.find<ThemeController>()
                .setTheme(FileImage(imgFile), current.id);
          }
          return SizedBox.expand(
            child: Image.file(
              imgFile,
              cacheHeight: cacheHeight,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const SizedBox.shrink(),
            ),
          );
        }

        return SizedBox.expand(
          child: CachedNetworkImage(
            memCacheHeight: cacheHeight,
            imageBuilder: (context, imageProvider) {
              if (Get.find<SettingsScreenController>().themeModetype.value ==
                  ThemeType.dynamic) {
                Future.delayed(
                  const Duration(milliseconds: 50),
                  () => Get.find<ThemeController>()
                      .setTheme(imageProvider, current.id),
                );
              }
              return Image(
                image: imageProvider,
                fit: BoxFit.cover,
              );
            },
            imageUrl: current.artUri.toString(),
            cacheKey: "${current.id}_song",
            errorWidget: (_, __, ___) => const SizedBox.shrink(),
          ),
        );
      },
    );
  }
}
