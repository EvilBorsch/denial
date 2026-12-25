import 'package:denial_flutter_sdk/models.dart';
import 'package:denial_flutter_sdk/settings.dart';
import 'package:denial_flutter_sdk/theme.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the complete settings document survives a JSON round trip', () {
    const settings = ShellSettings(
      localization: ShellLocalizationSettings(
        locale: ShellLocalePreference.simplifiedChinese,
        twentyFourHourClock: false,
      ),
      appearance: ShellAppearanceSettings(
        colorSchemePreference: DesktopColorSchemePreference.preferLight,
        accentSource: ShellAccentSource.custom,
        customAccentColor: Color(0xffc062ff),
        fontFamily: 'Noto Sans',
        windowCornerRadiusScale: 1.35,
        interfaceCornerRadiusScale: 0.7,
        panelOpacity: 0.78,
        transparencyMode: ShellTransparencyMode.glass,
        backdropBlurLevel: ShellBackdropBlurLevel.best,
        backdropBlurOpacityThreshold: 0.18,
        glass: ShellGlassConfiguration(
          appearance: ShellGlassAppearance.light,
          opacity: 0.42,
          windowOpacity: 0.73,
          appPanelOpacity: 0.58,
          blurSigma: 18,
          quality: 1,
          thickness: 26,
          refraction: 0.64,
          dispersion: 0.2,
          saturation: 1.3,
          tintStrength: 0.12,
          brightness: 0.08,
          lightAngle: 210,
          lightIntensity: 0.9,
          edgeStrength: 0.8,
          bevelWidthScale: 1.4,
          refractionDepthScale: 0.75,
          rimWidth: 2.5,
          rimFalloff: 1.2,
          oppositeLightStrength: 0.4,
        ),
        focusedWindowBorderEnabled: false,
        focusedWindowBorderWidth: 3,
        focusedWindowOpacity: 0.96,
        unfocusedWindowOpacity: 0.72,
        roundedWindowFrame: true,
        windowTransparencyAccepted: true,
        cursorSize: 44,
        homeLabelSize: 16,
        homeIconScale: 0.8,
        cursorThemeId: 'imported-theme-sha256',
        allowClientCursorSurfaces: false,
      ),
      layout: ShellLayoutSettings(
        windowLayout: DesktopWindowLayout.dwindle,
        workspacesEnabled: true,
        workspaceCount: 7,
        systemBarSide: SystemBarSide.right,
        systemBarOutputNames: <String>['DP-1', 'HDMI-A-1'],
        systemBarThickness: 46,
        maximizePadding: 18,
        minimizedWindowPlacement: MinimizedWindowPlacement.offscreen,
        clipboardTrayEdge: ClipboardTrayEdge.bottom,
        clipboardTrayExtent: 288,
      ),
      overlays: ShellOverlaySettings(
        launcher: ShellPopupPlacement(
          anchor: ShellPopupAnchor.topRight,
          width: 720,
          height: 650,
          margin: 20,
          hoverTriggerEnabled: false,
        ),
        openOverFullscreen: false,
      ),
      animations: ShellAnimationSettings(
        durationScale: 0.75,
        panelTravel: 24,
        animateLockScreen: false,
      ),
      lockScreen: ShellLockScreenSettings(
        dimAmount: 0.42,
        blurRadius: 14,
        clockStyle: LockClockStyle.editorial,
        clockScale: 1.15,
        showSystemStatus: false,
        showClockBattery: false,
      ),
      power: ShellPowerSettings(
        powerButtonAction: PowerButtonAction.hibernate,
        idleLockEnabled: false,
        idleLockTimeoutSeconds: 13 * 60,
        idleDpmsEnabled: false,
        idleDpmsTimeoutSeconds: 47,
        idleSuspendEnabled: true,
        idleSuspendAfterScreenOffSeconds: 72 * 60,
        suspendMode: SuspendMode.deep,
        stayAwake: true,
      ),
      applicationEnvironment: ShellApplicationEnvironmentSettings(
        variables: <String, String?>{
          'DISPLAY': null,
          'MOZ_ENABLE_WAYLAND': '1',
        },
        applications: <String, Map<String, String?>>{
          'org.mozilla.firefox.desktop': <String, String?>{
            'MOZ_ENABLE_WAYLAND': '0',
          },
        },
      ),
    );

    expect(ShellSettings.fromJson(settings.toJson()), settings);
    expect(settings.toJson()['version'], ShellSettings.schemaVersion);
  });

  test('each language preference persists by name and names its locale', () {
    for (final (preference, name, locale) in const [
      (ShellLocalePreference.system, 'system', null),
      (ShellLocalePreference.english, 'english', Locale('en')),
      (
        ShellLocalePreference.simplifiedChinese,
        'simplifiedChinese',
        Locale('zh'),
      ),
      (ShellLocalePreference.russian, 'russian', Locale('ru')),
    ]) {
      final settings = ShellSettings.fromJson(<String, dynamic>{
        'localization': <String, dynamic>{'locale': name},
      });
      expect(settings.localization.locale, preference);
      expect(settings.localization.localeOverride, locale);
      final written = settings.toJson()['localization']! as Map;
      expect(written['locale'], name);
    }
  });

  test('the power button turns the screen off by default', () {
    // A tablet: a short press of the power button in the desktop
    // presentation must not power the tablet off (erhai).
    expect(
      const ShellSettings().power.powerButtonAction,
      PowerButtonAction.dpms,
    );
    expect(
      ShellSettings.fromJson(<String, dynamic>{}).power.powerButtonAction,
      PowerButtonAction.dpms,
    );
  });

  test('overlays keep the full-screen edge switch and patch it alone', () {
    const previous = ShellSettings();
    final next = previous.copyWith(
      overlays: previous.overlays.copyWith(openOverFullscreen: false),
    );

    expect(previous.overlays.openOverFullscreen, isTrue);
    expect(
      ShellSettings.fromJson(next.toJson()).overlays.openOverFullscreen,
      isFalse,
    );
    expect(next.differenceFrom(previous), <String, Object?>{
      'overlays': <String, Object?>{'openOverFullscreen': false},
    });
    expect(
      next.overlays
          .withPlacement(
            ShellOverlaySurface.launcher,
            const ShellPopupPlacement(
              anchor: ShellPopupAnchor.centerLeft,
              width: 600,
              height: 400,
              margin: 8,
            ),
          )
          .openOverFullscreen,
      isFalse,
    );
  });

  test('power button action persists and produces a typed patch', () {
    const previous = ShellSettings(
      power: ShellPowerSettings(powerButtonAction: PowerButtonAction.dpms),
    );
    final next = previous.copyWith(
      power: previous.power.copyWith(
        powerButtonAction: PowerButtonAction.powerOff,
      ),
    );

    expect(
      ShellSettings.fromJson(next.toJson()).power.powerButtonAction,
      PowerButtonAction.powerOff,
    );
    expect(next.differenceFrom(previous), <String, Object?>{
      'power': <String, Object?>{'powerButtonAction': 'powerOff'},
    });
  });

  test('stay awake persists, patches alone and keeps the idle suspend', () {
    const previous = ShellSettings(
      power: ShellPowerSettings(idleSuspendEnabled: true),
    );
    final next = previous.copyWith(
      power: previous.power.copyWith(stayAwake: true),
    );

    // Absent in documents written before it existed: off.
    expect(
      ShellSettings.fromJson(<String, dynamic>{}).power.stayAwake,
      isFalse,
    );
    expect(previous.toJson()['power'], containsPair('stayAwake', false));
    expect(ShellSettings.fromJson(next.toJson()).power.stayAwake, isTrue);
    expect(next.differenceFrom(previous), <String, Object?>{
      'power': <String, Object?>{'stayAwake': true},
    });
    // The owner's idle suspend choice is untouched; only its effect pauses.
    expect(next.power.idleSuspendEnabled, isTrue);
    expect(previous.power.idleSuspendActive, isTrue);
    expect(next.power.idleSuspendActive, isFalse);
    expect(next.power.copyWith(stayAwake: false).idleSuspendActive, isTrue);
    expect(
      const ShellPowerSettings(stayAwake: false).idleSuspendActive,
      isFalse,
      reason: 'idle suspend stays off when the owner turned it off',
    );
  });

  test('windows are square and frameless by default, in older documents '
      'too, and the shell keeps its roundness', () {
    // A new user, the tablet's owner on eb19 (the focused-window border off;
    // its single roundness is no longer read since 0.6.10) and a user of
    // upstream Denial with an interface roundness: no window setting yet.
    const eb19 = <String, dynamic>{
      'cornerRadiusScale': 1.6,
      'focusedWindowBorderEnabled': false,
    };
    const upstream = <String, dynamic>{'interfaceCornerRadiusScale': 1.6};
    for (final appearance in [<String, dynamic>{}, eb19, upstream]) {
      final read = ShellSettings.fromJson(<String, dynamic>{
        'appearance': appearance,
      }).appearance;
      expect(read.roundedWindowFrame, isFalse);
      expect(read.windowCornerRadiusScale, 0.5);
    }

    // Written back, the switch is off and their own choices stay.
    Map<String, Object> written(Map<String, dynamic> appearance) =>
        ShellSettings.fromJson(<String, dynamic>{'appearance': appearance})
                .toJson()['appearance']!
            as Map<String, Object>;
    expect(written(eb19)['focusedWindowBorderEnabled'], isFalse);
    expect(written(eb19)['roundedWindowFrame'], isFalse);
    expect(written(upstream)['interfaceCornerRadiusScale'], 1.6);
    expect(written(upstream)['roundedWindowFrame'], isFalse);
  });

  test('rounded windows have their own roundness, apart from the shell', () {
    final owner = ShellSettings.fromJson(<String, dynamic>{
      'appearance': <String, dynamic>{'cornerRadiusScale': 1.6},
    });
    final rounded = owner.copyWith(
      appearance: owner.appearance.copyWith(
        roundedWindowFrame: true,
        windowCornerRadiusScale: 0.3,
      ),
    );

    // Turning rounding on writes the switch and its roundness, nothing else.
    expect(rounded.differenceFrom(owner), <String, Object?>{
      'appearance': <String, Object?>{
        'roundedWindowFrame': true,
        'windowCornerRadiusScale': 0.3,
      },
    });
    final read = ShellSettings.fromJson(rounded.toJson()).appearance;
    expect(read.roundedWindowFrame, isTrue);
    expect(read.windowCornerRadiusScale, 0.3);
    expect(read.interfaceCornerRadiusScale, 1.2);

    // A malformed switch is off; the roundness stays in the slider's range.
    final malformed = ShellSettings.fromJson(<String, dynamic>{
      'appearance': <String, dynamic>{
        'roundedWindowFrame': 'yes',
        'windowCornerRadiusScale': 9,
      },
    }).appearance;
    expect(malformed.roundedWindowFrame, isFalse);
    expect(malformed.windowCornerRadiusScale, ShellRoundness.maximum);
  });

  test('the presentation follows the keyboard by default and keeps the '
      'last one chosen', () {
    // Absent in documents written before it existed: following the
    // keyboard, nothing chosen yet.
    final before = ShellSettings.fromJson(<String, dynamic>{});
    expect(before.presentation, const ShellPresentationSettings());
    expect(before.presentation.followKeyboard, isTrue);
    expect(before.presentation.mode, isNull);
    expect(before.presentation.modeKeyboard, isNull);
    expect(before.toJson()['presentation'], <String, Object>{
      'followKeyboard': true,
    });

    final chosen = before.copyWith(
      presentation: const ShellPresentationSettings(
        followKeyboard: false,
        mode: ShellPresentationMode.desktop,
        modeKeyboard: false,
      ),
    );
    final json = chosen.toJson();
    expect(json['presentation'], <String, Object>{
      'followKeyboard': false,
      'mode': 'desktop',
      'modeKeyboard': false,
    });
    expect(ShellSettings.fromJson(json).presentation, chosen.presentation);
    expect(chosen.differenceFrom(before), <String, Object?>{
      'presentation': <String, Object>{
        'followKeyboard': false,
        'mode': 'desktop',
        'modeKeyboard': false,
      },
    });

    // An unknown mode is none chosen; a malformed key its default.
    final malformed = ShellSettings.fromJson(<String, dynamic>{
      'presentation': <String, dynamic>{
        'followKeyboard': 'no',
        'mode': 'phone',
        'modeKeyboard': 1,
      },
    }).presentation;
    expect(malformed, const ShellPresentationSettings());
    expect(
      ShellSettings.fromJson(<String, dynamic>{'presentation': 'desktop'})
          .presentation,
      const ShellPresentationSettings(),
    );
  });

  test('malformed settings fail safe and bounded values are clamped', () {
    final settings = ShellSettings.fromJson(<String, dynamic>{
      'version': 999,
      'localization': <String, dynamic>{'locale': 'future-locale'},
      'appearance': <String, dynamic>{
        'accentSource': 'future-source',
        'fontFamily': 'invalid\u0000family',
        'windowCornerRadiusScale': 400,
        'interfaceCornerRadiusScale': -3,
        'panelOpacity': 0.01,
        'cursorSize': 400,
        'homeLabelSize': 400,
        'homeIconScale': 0.1,
        'cursorThemeId': '\u0000invalid',
        'allowClientCursorSurfaces': 'sometimes',
      },
      'layout': <String, dynamic>{
        'windowLayout': 'future-layout',
        'systemBarSide': 'diagonal',
        'systemBarOutputs': <Object?>[' DP-1 ', 42, ''],
        'systemBarThickness': double.nan,
        'maximizePadding': -20,
        'minimizedWindowPlacement': 'somewhere-else',
        'clipboardTrayExtent': 5000,
      },
      'power': <String, dynamic>{
        'idleLockEnabled': 'sometimes',
        'idleLockTimeoutSeconds': 90000,
        'idleDpmsEnabled': 'sometimes',
        'idleDpmsTimeoutSeconds': 90000,
        'idleSuspendEnabled': 'sometimes',
        'idleSuspendAfterScreenOffSeconds': 2,
        'stayAwake': 'sometimes',
      },
    });

    expect(settings.localization.locale, ShellLocalePreference.system);
    expect(settings.appearance.accentSource, ShellAccentSource.custom);
    expect(settings.appearance.fontFamily, isEmpty);
    expect(settings.appearance.windowCornerRadiusScale, ShellRoundness.maximum);
    expect(
      settings.appearance.interfaceCornerRadiusScale,
      ShellRoundness.minimum,
    );
    expect(settings.appearance.panelOpacity, ShellOpacity.minimumPanel);
    expect(settings.appearance.cursorSize, shellCursorMaximumSize);
    expect(settings.appearance.homeLabelSize, 18);
    expect(settings.appearance.homeIconScale, 0.7);
    expect(settings.appearance.cursorThemeId, 'bibata_modern_ice');
    expect(settings.appearance.allowClientCursorSurfaces, isTrue);
    expect(settings.layout.windowLayout, DesktopWindowLayout.stacking);
    expect(settings.layout.systemBarSide, isNull);
    expect(settings.layout.systemBarOutputNames, <String>['DP-1']);
    expect(settings.layout.systemBarThickness, 33);
    expect(settings.layout.maximizePadding, 0);
    expect(
      settings.layout.minimizedWindowPlacement,
      MinimizedWindowPlacement.offscreen,
    );
    expect(settings.layout.clipboardTrayExtent, clipboardTrayMaximumExtent);
    expect(settings.power.idleLockEnabled, isTrue);
    expect(settings.power.idleLockTimeoutSeconds, 7200);
    expect(settings.power.idleDpmsEnabled, isTrue);
    expect(settings.power.idleDpmsTimeoutSeconds, 7200);
    expect(settings.power.idleSuspendEnabled, isFalse);
    expect(settings.power.idleSuspendAfterScreenOffSeconds, 30);
    expect(settings.power.stayAwake, isFalse);
  });

  test('the idle timeouts stand alone: sleep may come before the display '
      'timeout', () {
    // The tablet's owner: the screen off after 30 min, sleep 5 min after it.
    final settings = ShellSettings.fromJson(<String, dynamic>{
      'power': <String, dynamic>{
        'idleLockTimeoutSeconds': 5400,
        'idleDpmsTimeoutSeconds': 1800,
        'idleSuspendAfterScreenOffSeconds': 300,
      },
    });

    expect(settings.power.idleDpmsTimeoutSeconds, 1800);
    expect(settings.power.idleSuspendAfterScreenOffSeconds, 300);
    expect(settings.power.idleLockTimeoutSeconds, 5400);
    final written = settings.toJson()['power']! as Map;
    expect(written['idleSuspendAfterScreenOffSeconds'], 300);
    expect(written.containsKey('idleSuspendTimeoutSeconds'), isFalse);
  });

  test('sleep after the screen turns off reads only its own key', () {
    // deniald carries an old idleSuspendTimeoutSeconds over once; the shell
    // never reads it.
    expect(
      ShellSettings.fromJson(<String, dynamic>{
        'power': <String, dynamic>{'idleSuspendTimeoutSeconds': 300},
      }).power.idleSuspendAfterScreenOffSeconds,
      15 * 60,
    );
    expect(
      const ShellPowerSettings().idleSuspendAfterScreenOffSeconds,
      15 * 60,
    );
  });

  test('idle timeouts go down to half a minute', () {
    final settings = ShellSettings.fromJson(<String, dynamic>{
      'power': <String, dynamic>{
        'idleLockTimeoutSeconds': 10,
        'idleDpmsTimeoutSeconds': 30,
      },
    });

    expect(settings.power.idleDpmsTimeoutSeconds, 30);
    expect(settings.power.idleLockTimeoutSeconds, 30);
  });

  test('phone lock and notification choices survive a round trip', () {
    final settings = ShellSettings.fromJson(<String, dynamic>{
      'lockScreen': <String, dynamic>{'fingerprintUnlock': false},
      'power': <String, dynamic>{'screenOffLockDelaySeconds': 7200},
      'notifications': <String, dynamic>{
        'doNotDisturb': true,
        'lockPreview': 'hidden',
        'wakeScreen': true,
      },
      'sound': <String, dynamic>{
        'keyboardVibration': false,
        'swipeVibration': true,
        'vibration': false,
        'vibrationStrength': 9,
        'ringVolume': 0.65,
        'notificationVolume': 0.25,
        'alarmVolume': 0,
      },
    });

    expect(settings.lockScreen.fingerprintUnlock, isFalse);
    expect(
      settings.power.screenOffLockDelaySeconds,
      ShellPowerSettings.maximumScreenOffLockDelaySeconds,
    );
    expect(settings.notifications.doNotDisturb, isTrue);
    expect(settings.notifications.lockPreview, NotificationPreviewMode.hidden);
    expect(settings.notifications.wakeScreen, isTrue);
    expect(settings.sound.keyboardVibration, isFalse);
    expect(settings.sound.swipeVibration, isTrue);
    expect(settings.sound.vibration, isFalse);
    expect(settings.sound.vibrationStrength, vibrationStrengthMaximum);
    expect(settings.sound.ringVolume, 0.65);
    expect(settings.sound.notificationVolume, 0.25);
    expect(settings.sound.alarmVolume, alarmVolumeMinimum);
    expect(ShellSettings.fromJson(settings.toJson()), settings);
  });

  test('the phone screen stays on beside a monitor until set off', () {
    expect(
      ShellSettings.fromJson(const {}).power.phoneScreenWithMonitor,
      isTrue,
    );
    for (final invalid in <Object?>[null, 0, 'false']) {
      expect(
        ShellSettings.fromJson(<String, dynamic>{
          'power': <String, dynamic>{'phoneScreenWithMonitor': invalid},
        }).power.phoneScreenWithMonitor,
        isTrue,
      );
    }
    final off = ShellSettings.fromJson(<String, dynamic>{
      'power': <String, dynamic>{'phoneScreenWithMonitor': false},
    });
    expect(off.power.phoneScreenWithMonitor, isFalse);
    expect(ShellSettings.fromJson(off.toJson()), off);
  });

  test('windows and the interface have roundness of their own', () {
    // The roundness kept before, one or per shell, is not read: each takes
    // its default, windows 25% and the interface 60% of the slider.
    final settings = ShellSettings.fromJson(<String, dynamic>{
      'appearance': <String, dynamic>{
        'cornerRadiusScale': 1.8,
        'monitorCornerRadiusScale': 1.2,
        'desktopCornerRadiusScale': 1.4,
        'mobileCornerRadiusScale': 0.3,
        'panelRadius': 42,
      },
    });

    expect(settings.appearance.windowCornerRadiusScale, 0.5);
    expect(settings.appearance.interfaceCornerRadiusScale, 1.2);
    final appearance = settings.toJson()['appearance']! as Map<String, Object>;
    for (final old in <String>[
      'cornerRadiusScale',
      'monitorCornerRadiusScale',
      'desktopCornerRadiusScale',
      'mobileCornerRadiusScale',
      'panelRadius',
    ]) {
      expect(appearance.containsKey(old), isFalse, reason: old);
    }
  });

  test('the legacy backdrop toggle migrates to a transparency mode', () {
    final disabled = ShellSettings.fromJson(<String, dynamic>{
      'appearance': <String, dynamic>{'backdropBlurEnabled': false},
    });
    final enabled = ShellSettings.fromJson(<String, dynamic>{
      'appearance': <String, dynamic>{'backdropBlurEnabled': true},
    });

    expect(disabled.appearance.transparencyMode, ShellTransparencyMode.off);
    expect(enabled.appearance.transparencyMode, ShellTransparencyMode.blur);
  });
}
