import 'package:denial_flutter_sdk/models.dart' show DenialKeyboardLayout;
import 'package:denial_flutter_sdk/state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../widgets/osk/osk_layouts.dart';

/// Экран блокировки открывается с первой латинской раскладкой: иначе пароль,
/// набранный после русского текста, вводится кириллицей, а его точки этого не
/// показывают. Сменить раскладку на самом экране блокировки можно, после
/// разблокировки возвращается та, в которой пользователь печатал.
final lockScreenLayoutProvider = NotifierProvider<LockScreenLayout, void>(
  LockScreenLayout.new,
);

class LockScreenLayout extends Notifier<void> {
  /// Раскладка до блокировки; `null`, пока сеанс открыт.
  int? _typingLayout;

  @override
  void build() {
    ref.listen(
      shellControllerProvider.select((state) => state.locked),
      (_, _) => _follow(),
    );
    // При включении планшета сеанс заблокирован раньше, чем deniald сообщит
    // раскладки.
    ref.listen(
      keyboardConfigurationProvider.select((state) => state.configuration),
      (_, _) => _follow(),
      fireImmediately: true,
    );
  }

  void _follow() {
    final keyboard = ref.read(keyboardConfigurationProvider).configuration;
    if (keyboard == null) return;
    final bridge = ref.read(denialBridgeProvider);
    final typing = _typingLayout;
    if (!ref.read(shellControllerProvider).locked) {
      _typingLayout = null;
      if (typing != null && typing != keyboard.activeLayout) {
        bridge.selectKeyboardLayout(typing);
      }
      return;
    }
    if (typing != null) return;
    _typingLayout = keyboard.activeLayout;
    bool isLatin(DenialKeyboardLayout layout) =>
        oskLetterLayout(layout.layout, layout.variant).isLatin;
    if (isLatin(keyboard.active)) return;
    final latin = keyboard.layouts.indexWhere(isLatin);
    if (latin >= 0) bridge.selectKeyboardLayout(latin);
  }
}
