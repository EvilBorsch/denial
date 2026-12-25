import 'package:denial_flutter_sdk/applications.dart';
import 'package:denial_flutter_sdk/launcher.dart';
import 'package:denial_flutter_sdk/localization.dart';
import 'package:denial_flutter_sdk/rendering.dart';
import 'package:denial_flutter_sdk/shell_theme.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/default_shell/panel_composition.dart';
import '../launcher/widgets/app_icon_slot.dart';
import '../search/shell_search_backend.dart';
import 'desktop_workspace.dart';

/// Runtime adapter for a launcher plugin that replaces the one search as the
/// desktop's launcher. The shipped shell has none since eb19: a bare Super
/// and four fingers up open the one search. A plugin gets the apps of the
/// one index and does its own presentation.
class DesktopApplicationLauncher extends ConsumerStatefulWidget {
  const DesktopApplicationLauncher({
    super.key,
    this.active = true,
    required this.searchFocusNode,
    required this.onEnter,
    required this.onExit,
    required this.onDismiss,
    required this.onLaunch,
    required this.onLaunchLocal,
    required this.onShowMenu,
  });

  /// True while the launcher is open or animating. When false (completely
  /// closed and offstage), the launcher avoids subscribing to live application
  /// or workspace providers.
  final bool active;
  final FocusNode searchFocusNode;
  final VoidCallback onEnter;
  final VoidCallback onExit;
  final VoidCallback onDismiss;
  final ValueChanged<DesktopApp> onLaunch;
  final ValueChanged<LocalFlutterApplication> onLaunchLocal;

  /// Opens the menu of an app at a position in global coordinates.
  final void Function(DesktopApp app, Offset position) onShowMenu;

  @override
  ConsumerState<DesktopApplicationLauncher> createState() =>
      _DesktopApplicationLauncherHostState();
}

class _DesktopApplicationLauncherHostState
    extends ConsumerState<DesktopApplicationLauncher> {
  final ShellSearchIndexCache _indexCache = ShellSearchIndexCache();
  ShellSearchIndex _index = ShellSearchIndex.empty;

  /// What the launcher sources found for the last search, by result ID.
  Map<String, LauncherResult> _results = const {};
  int _searches = 0;

  Future<List<LauncherApplication>> _search(String query) async {
    final search = ++_searches;
    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      _results = const {};
      return const [];
    }
    final found = await Future.wait([
      for (final source in ref.read(launcherSourcesProvider))
        Future(() => source.search(trimmed))
            .then(
              (results) => [
                for (final result in results)
                  ('result:${source.id}:${result.id}', result),
              ],
            )
            // One failing source must not hide what the others found.
            .catchError((Object error) {
              debugPrint('Launcher source ${source.id} failed: $error');
              return const <(String, LauncherResult)>[];
            }),
    ]);
    if (search != _searches) return const [];
    _results = {
      for (final results in found)
        for (final (id, result) in results) id: result,
    };
    return List.unmodifiable([
      for (final MapEntry(key: id, value: result) in _results.entries)
        LauncherApplication(
          id: id,
          name: result.name,
          searchableText: result.name.toLowerCase(),
        ),
    ]);
  }

  void _launch(String id) {
    if (_results[id] case final result?) {
      widget.onDismiss();
      result.onActivate();
    } else if (_index[id] case final app?) {
      if (app.desktopApp case final desktop?) {
        widget.onLaunch(desktop);
      } else if (app.localApp case final local?) {
        widget.onLaunchLocal(local);
      }
    }
  }

  /// Only an installed app has shortcuts and an App info page.
  void _showMenu(String id, Offset position) {
    if (_index[id]?.desktopApp case final app?) {
      widget.onShowMenu(app, position);
    }
  }

  Widget _buildIcon(BuildContext context, String id) {
    if (_results[id] case final result?) return result.buildIcon(context);
    final app = _index[id];
    if (app?.localApp case final local?) {
      return ExcludeSemantics(
        child: AppIconSlot(
          path: null,
          symbol: local.icon,
          original: Icon(
            local.icon,
            size: 46,
            color: context.shellTheme.accentPalette.primary,
          ),
        ),
      );
    }
    final desktopApp = app?.desktopApp;
    return AppIconSlot(
      app: desktopApp,
      path: desktopApp?.iconPath,
      original: DeferredAppIcon(iconPath: desktopApp?.iconPath),
    );
  }

  @override
  void didUpdateWidget(covariant DesktopApplicationLauncher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active && !widget.active) {
      _searches++;
      _results = const {};
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.active) {
      return const SizedBox.shrink();
    }
    final plugin = ref.watch(desktopLauncherProvider);
    if (plugin == null) return const SizedBox.shrink();
    _index = _indexCache.resolve(context, ref);
    return plugin.build(
      context,
      launcher: LauncherContext(
        applications: _index.launcherApplications,
        recentApplicationIds: ref.watch(applicationRecentsProvider),
        visible: ref.watch(
          desktopWorkspaceProvider.select((state) => state.launcherOpen),
        ),
        searchFocusNode: widget.searchFocusNode,
        onEnter: widget.onEnter,
        onExit: widget.onExit,
        onDismiss: widget.onDismiss,
        onLaunch: _launch,
        onShowMenu: _showMenu,
        buildIcon: _buildIcon,
        search: _search,
        strings: _RuntimeLauncherStrings(context.l10n),
        linkCursor: ShellMouseCursors.link,
        textCursor: ShellMouseCursors.text,
      ),
    );
  }
}

class _RuntimeLauncherStrings implements LauncherStrings {
  const _RuntimeLauncherStrings(this.l10n);
  final AppLocalizations l10n;
  @override
  String get suggestionsTitle => l10n.desktopApplicationSuggestionsTitle;
  @override
  String get searchApplications => l10n.desktopSearchApplications;
  @override
  String get clearSearch => l10n.desktopClearApplicationSearch;
  @override
  String get noApplicationsFound => l10n.desktopNoApplicationsFound;
  @override
  String get loadingApplications => l10n.desktopLoadingApplications;
  @override
  String launchApplication(String name) => l10n.desktopLaunchApplication(name);
}
