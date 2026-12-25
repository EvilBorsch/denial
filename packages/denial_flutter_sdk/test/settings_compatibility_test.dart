import 'dart:convert';

import 'package:denial_flutter_sdk/settings.dart';
import 'package:denial_flutter_sdk/src/settings/settings_document.dart';
import 'package:flutter_test/flutter_test.dart';

/// What a tablet running 0.7.6-1+eb1 serves: the owner's own choices, with
/// sections only deniald reads (`shortcuts`, `charging`, `apps`) among them.
const _tabletDocument = <String, Object?>{
  'version': 30,
  'localization': {'locale': 'russian', 'twentyFourHourClock': true},
  'appearance': {
    'colorSchemePreference': 'preferDark',
    'transparencyMode': 'glass',
    'panelOpacity': 0.78,
    'homeLabelSize': 14.0,
    'roundedWindowFrame': true,
  },
  'layout': {'windowLayout': 'screens', 'workspacesEnabled': true},
  'lockScreen': {'clockStyle': 'editorial', 'blurRadius': 14.0},
  'power': {
    'powerButtonAction': 'dpms',
    'idleLockEnabled': true,
    'idleDpmsEnabled': true,
    'idleDpmsTimeoutSeconds': 30,
    'idleSuspendEnabled': true,
    'idleSuspendAfterScreenOffSeconds': 300,
    'stayAwake': true,
  },
  'presentation': {
    'followKeyboard': true,
    'mode': 'desktop',
    'modeKeyboard': true,
  },
  'osk': {
    'autocorrect': false,
    'predictionLanguages': ['en', 'ru'],
    'split': false,
  },
  'shortcuts': {'preset': 'mac'},
  'charging': {'bypass': true, 'bypassFloor': 40},
  'apps': {'scale': 1.0},
  'plugins': {
    'denial_desktop.mobile_quick_tiles':
        '{"visible":["builtin:wifi","builtin:stay_awake",'
        '"builtin:bypass_charging","builtin:screen_off","builtin:sleep"],'
        '"hidden":["builtin:media"]}',
  },
};

/// Every value of [expected], section by section, as [actual] has it.
void _expectKept(Map<String, Object?> actual, Map<String, Object?> expected) {
  for (final MapEntry(key: section, value: values) in expected.entries) {
    if (values is Map<String, Object?>) {
      for (final MapEntry(:key, :value) in values.entries) {
        expect((actual[section]! as Map)[key], value, reason: '$section.$key');
      }
    } else {
      expect(actual[section], values, reason: section);
    }
  }
}

void main() {
  test('settings written before 0.7.12 load and save without a loss', () {
    final document = SettingsDocumentProjection()
      ..remember(revision: 1, document: jsonEncode(_tabletDocument));
    final settings = ShellSettings.fromJson(
      jsonDecode(jsonEncode(_tabletDocument)) as Map<String, dynamic>,
    );

    expect(settings.layout.windowLayout, DesktopWindowLayout.screens);
    expect(settings.power.stayAwake, isTrue);
    expect(settings.presentation.mode, ShellPresentationMode.desktop);
    expect(settings.osk.predictionLanguages, ['en', 'ru']);

    // What this version adds stays out of the way until it is chosen.
    expect(settings.display, const ShellDisplaySettings());
    expect(settings.display.nightLight.enabled, isFalse);
    expect(settings.lockScreen.shortcutLeft, LockShortcut.none);
    expect(settings.lockScreen.shortcutRight, LockShortcut.none);
    expect(settings.osk.height, 1);
    expect(settings.appearance.homeIconScale, 1);

    _expectKept(
      jsonDecode(document.encode(settings.toJson())) as Map<String, Object?>,
      _tabletDocument,
    );
  });

  test('settings changed in this version stay readable after a rollback', () {
    final document = SettingsDocumentProjection()
      ..remember(revision: 1, document: jsonEncode(_tabletDocument));
    final loaded = ShellSettings.fromJson(
      jsonDecode(jsonEncode(_tabletDocument)) as Map<String, dynamic>,
    );
    final changed = loaded.copyWith(
      power: loaded.power.copyWith(stayAwake: false),
      appearance: loaded.appearance.copyWith(homeIconScale: 0.8),
      lockScreen: loaded.lockScreen.copyWith(
        shortcutLeft: LockShortcut.flashlight,
      ),
      display: loaded.display.copyWith(
        nightLight: loaded.display.nightLight.copyWith(enabled: true),
      ),
    );
    final saved =
        jsonDecode(document.encode(changed.toJson())) as Map<String, Object?>;

    // deniald 0.7.6 takes a document of version 30 only, and reads the keys it
    // knows by the names and types it wrote them with.
    _expectKept(saved, {
      ..._tabletDocument,
      'version': 30,
      'power': {
        ..._tabletDocument['power']! as Map<String, Object?>,
        'stayAwake': false,
      },
    });

    // The new choices are there again once the update returns.
    document.remember(revision: 2, document: jsonEncode(saved));
    final returned = ShellSettings.fromJson(saved);
    expect(returned.display.nightLight.enabled, isTrue);
    expect(returned.lockScreen.shortcutLeft, LockShortcut.flashlight);
    expect(returned.appearance.homeIconScale, 0.8);
    expect(returned.power.stayAwake, isFalse);
  });
}
