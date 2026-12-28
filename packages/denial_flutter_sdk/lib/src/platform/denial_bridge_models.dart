import '../models/audio.dart';

enum DenialShellAction {
  applications,
  dashboard,
  overview,
  windowSwitcherNext,
  windowSwitcherPrevious,
  windowSwitcherEnd,
  clipboard,
  screenshotPrepare,
  screenshotTextureReady,
  screenshotDone,
  clientPointerPressed,
  wallpaper,
  openSettings,
  workspaceChanged,
  focusLeft,
  focusRight,
  focusUp,
  focusDown,

  /// deniald captured a full-screen screenshot (Power plus Volume Down).
  screenshotCaptured,

  /// Settings asked for the tablet lock screen editor.
  lockScreenEditor,

  /// Show the windows of the focused app (full-screen apps layout, three
  /// fingers down).
  appWindows,

  /// The app switcher (Alt+Tab, or Cmd+Tab in the Mac preset): step the
  /// selected app forward or back. The first step opens the switcher.
  appSwitcherNext,
  appSwitcherPrevious,

  /// Step the windows of the selected app (grave, Shift+grave). Without an
  /// open switcher it steps the focused app's windows.
  appSwitcherWindowNext,
  appSwitcherWindowPrevious,

  /// The switcher's modifier was released: switch to the selection.
  appSwitcherEnd,

  /// Escape while the switcher's modifier is held: close without switching.
  appSwitcherCancel,

  /// Open search: the global overlay, or the open overview's search field.
  search,

  /// A gesture that follows the fingers or the pointer; see
  /// [DenialShellActionEvent.gesture].
  shellGesture,

  /// deniald's answer to [DenialBridge.requestPresentationCover]: the frame on
  /// screen frozen in the texture [DenialShellActionEvent.textureId], or
  /// none (null) when it has no frozen frame to give.
  presentationCover,

  /// Four fingers pinched in on the tablet presentation's screen: the app in
  /// front goes home and closes, as one closed from Recents.
  closeApp,
}

/// The direction of a [DenialShellAction.shellGesture]: three fingers (or a
/// middle-button drag) up or down.
enum DenialShellGestureKind { up, down }

enum DenialShellGesturePhase {
  begin,
  update,

  /// The fingers lifted; [DenialShellGesture.committed] says whether the
  /// view opens.
  end,

  /// Abandoned: another gesture took over, the session locked, ...
  cancel,
}

class DenialShellGesture {
  const DenialShellGesture({
    required this.kind,
    required this.phase,
    required this.progress,
    required this.velocity,
    required this.committed,
  });

  final DenialShellGestureKind kind;
  final DenialShellGesturePhase phase;

  /// 0 at rest, 1 when the view is fully open; may leave 0..1.
  final double progress;

  /// Progress per second at [DenialShellGesturePhase.end].
  final double velocity;

  /// At [DenialShellGesturePhase.end]: true when the gesture opens its view.
  final bool committed;
}

class DenialShellActionEvent {
  const DenialShellActionEvent({
    required this.action,
    required this.monitorId,
    required this.requestId,
    required this.textureId,
    required this.workspaceId,
    this.gesture,
  });

  final DenialShellAction action;
  final int? monitorId;
  final int requestId;
  final int? textureId;
  final int? workspaceId;

  /// Only for [DenialShellAction.shellGesture].
  final DenialShellGesture? gesture;
}

// The bridge and services share these immutable snapshots without remapping.
typedef DenialCallVolume = ({int previous, int step, int maximum});
typedef DenialCallVolumeSnapshot = ({bool available, int step, int maximum});
typedef DenialRingVolume = ({double previous, double level});
typedef DenialAudioState = AudioLevelState;
typedef DenialAudioStream = AppAudioStream;
typedef DenialAudioDevice = AudioOutputDevice;

class DenialBrightnessState {
  const DenialBrightnessState({
    required this.monitorId,
    required this.level,
    this.completesRead = false,
    this.automatic = false,
  });

  final int monitorId;
  final double level;

  /// Whether the light around the device moved the level, not the user.
  final bool automatic;

  /// Whether this update satisfied an explicit state read from Dart.
  ///
  /// Reconciliation reads seed controls but must not present the transient
  /// brightness HUD as though the user changed the hardware level.
  final bool completesRead;
}

class DenialSoftwareDimmingState {
  const DenialSoftwareDimmingState({
    required this.monitorId,
    required this.level,
    required this.supported,
    this.completesRead = false,
  });

  final int monitorId;
  final double level;
  final bool supported;
  final bool completesRead;
}

/// What Denial does with the camera over the lock screen, in the order of its
/// bytes.
enum DenialLockCameraPhase {
  closed,

  /// The app starts; the lock screen stays.
  starting,

  /// The app's window shows over the lock screen.
  showing,

  /// It cannot show there: it needs the PIN like any other app.
  refused,

  /// The phone was unlocked under it, and it is the app in front.
  unlocked,
}

class DenialLockCamera {
  const DenialLockCamera({
    required this.phase,
    required this.request,
    required this.windowId,
  });

  static const closed = DenialLockCamera(
    phase: DenialLockCameraPhase.closed,
    request: 0,
    windowId: 0,
  );

  final DenialLockCameraPhase phase;

  /// Counts the requests, so that one refusal is told from the next.
  final int request;

  /// The window that shows, or 0.
  final int windowId;

  @override
  bool operator ==(Object other) =>
      other is DenialLockCamera &&
      other.phase == phase &&
      other.request == request &&
      other.windowId == windowId;

  @override
  int get hashCode => Object.hash(phase, request, windowId);
}

class DenialFlashlightState {
  const DenialFlashlightState({
    required this.available,
    required this.on,
    required this.level,
    this.completesRead = false,
  });

  final bool available;
  final bool on;
  final double level;
  final bool completesRead;
}

/// Visual and semantic role of the software keyboard's Enter key.
enum DenialTextInputEnterAction {
  standard,
  newline,
  go,
  search,
  send,
  next,
  done,
  previous,
}

class DenialTextInputState {
  const DenialTextInputState({
    required this.active,
    required this.inputPanelVisible,
    required this.legacy,
    required this.contentHint,
    required this.contentPurpose,
    this.activationSerial = 0,
    this.inputMethod = false,
    this.textBeforeCursor,
    this.textBeforeCursorAtStart = false,
    this.enterAction = DenialTextInputEnterAction.standard,
    this.selectionSerial = 0,
    this.selectionEditable = false,
    this.selectionRect,
  });

  final bool active;
  final bool inputPanelVisible;
  final bool legacy;
  final int contentHint;
  final int contentPurpose;
  final int activationSerial;

  /// An input method such as Fcitx composes the field: its candidates,
  /// corrections and capitals replace the software keyboard's own.
  final bool inputMethod;

  /// Up to 64 UTF-8 bytes immediately before the cursor, when the editor
  /// reports surrounding text and is not hidden or sensitive.
  final String? textBeforeCursor;

  /// True when [textBeforeCursor] reaches the start of the editor's reported
  /// surrounding text.
  final bool textBeforeCursorAtStart;

  /// Visual and semantic role of the software keyboard's Enter key.
  final DenialTextInputEnterAction enterAction;

  /// Non-zero while the focused editor or client exposes a non-sensitive text
  /// selection. Increments for each new selection.
  final int selectionSerial;

  /// True when the active selection belongs to an editable non-terminal field.
  final bool selectionEditable;

  /// Optional anchor rectangle in Flutter logical coordinates reported by a
  /// Wayland `text-input-v3` editor's cursor rectangle.
  final DenialSelectionRect? selectionRect;

  bool get hasSelection => selectionSerial != 0;
}

class DenialSelectionRect {
  const DenialSelectionRect({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
  });

  final double x;
  final double y;
  final double width;
  final double height;

  @override
  bool operator ==(Object other) =>
      other is DenialSelectionRect &&
      other.x == x &&
      other.y == y &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(x, y, width, height);
}

/// Suggestions for the word the software keyboard is typing.
class DenialTextPrediction {
  const DenialTextPrediction({
    required this.serial,
    required this.word,
    required this.correction,
    required this.suggestions,
    required this.languages,
    this.nextLetters = const {},
  });

  /// The serial of the request this answers.
  final int serial;
  final String word;

  /// What a space commits instead of [word], when it looks mistyped.
  final String? correction;

  /// Other words, best first; never [word] or [correction].
  final List<String> suggestions;

  /// The languages the suggestions come from, such as `en` and `it`.
  final List<String> languages;

  /// Какие буквы бывают после [word] и как часто, в долях единицы; пробел —
  /// слово на нём заканчивается. Для пустого слова — первые буквы слов.
  final Map<String, double> nextLetters;
}

class DenialSettingsDocument {
  const DenialSettingsDocument({required this.revision, required this.json});

  final int revision;
  final String json;
}
