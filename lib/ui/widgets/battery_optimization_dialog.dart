import 'package:flutter/material.dart';
import 'package:get/get.dart';
import '/services/permission_service.dart';
import '../screens/Settings/settings_screen_controller.dart';

class BatteryOptimizationDialog extends StatelessWidget {
  const BatteryOptimizationDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final accent = theme.colorScheme.secondary;

    return AlertDialog(
      backgroundColor: theme.dialogTheme.backgroundColor ?? theme.colorScheme.surface,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      title: Row(
        children: [
          Icon(Icons.battery_saver_rounded, color: accent, size: 28),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              "Background Playback",
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            "Android battery optimization stops RhyThm Music in the background after playing a few songs.",
            style: theme.textTheme.bodyMedium,
          ),
          const SizedBox(height: 10),
          Text(
            "Tap Allow to open battery settings and select 'Unrestricted' or 'Don't optimize' so your music never stops in the background.",
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.textTheme.bodyMedium?.color?.withValues(alpha: 0.85),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text("Later"),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: accent,
            foregroundColor: Colors.white,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
            ),
          ),
          onPressed: () async {
            Navigator.of(context).pop(true);
            await PermissionService.requestOrOpenBatteryOptimizationSettings();
            if (Get.isRegistered<SettingsScreenController>()) {
              await Get.find<SettingsScreenController>()
                  .refreshBatteryOptimizationStatus();
            }
          },
          child: const Text("Allow"),
        ),
      ],
    );
  }
}

