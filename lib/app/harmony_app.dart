import 'package:flutter/widgets.dart';

import '../gallery/gallery_consent_screen.dart';
import '../platform/storage/settings_store.dart';
import 'app_dependencies.dart';
import 'legal_consent_gate.dart';
import 'trafarch_app.dart';

class HarmonyApp extends StatelessWidget {
  const HarmonyApp({super.key, this.settingsStore, this.createDependencies});
  final SettingsStore? settingsStore;
  final AppDependencies Function(SettingsStore)? createDependencies;

  @override
  Widget build(BuildContext context) {
    final store = settingsStore ?? FileSettingsStore();
    return LegalConsentGate(
      settingsStore: store,
      screenBuilder: GalleryConsentScreen.new,
      child: TransitCardAnalyzerApp(
        createDependencies: () =>
            createDependencies?.call(store) ??
            AppDependencies(settingsStore: store),
      ),
    );
  }
}
