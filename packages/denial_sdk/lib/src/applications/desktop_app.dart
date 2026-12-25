/// Desktop-entry metadata shared with Denial's application catalog.
///
/// [exec] is desktop-entry data, not a shell command for plugins to execute.
/// Application launching remains a native runtime operation.
class const DesktopApp({
  required final String id,
  required final String name,
  required final String exec,
  required final String desktopPath,
  required final List<String> categories,
  final List<String> keywords = const <String>[],

  /// What the entry says the application is: its generic name and its comment.
  final String? description,
  final String? icon,
  final String? iconPath,
  final String? startupWmClass,

  /// The entry's own words before translation (its `Name`, `GenericName`
  /// and `Keywords`) where they differ from [name] and [keywords], so that a
  /// search in English also finds an app whose name is translated.
  final List<String> untranslatedNames = const <String>[],
  final List<DesktopAppAction> actions = const <DesktopAppAction>[],
}) {
  String get searchableText => <String>[
    id,
    name,
    ...categories,
    ...keywords,
    ...untranslatedNames,
  ].join(' ').toLowerCase();
}

/// One of an application's own shortcuts: a `[Desktop Action id]` group its
/// entry lists under `Actions`, such as a browser's New Private Window.
///
/// [exec] is desktop-entry data with the same field codes as the entry's
/// own `Exec`; launching it remains a native runtime operation.
class const DesktopAppAction({
  required final String id,
  required final String name,
  required final String exec,
  final String? icon,
  final String? iconPath,
}) {
  @override
  bool operator ==(Object other) =>
      other is DesktopAppAction &&
      other.id == id &&
      other.name == name &&
      other.exec == exec &&
      other.icon == icon &&
      other.iconPath == iconPath;

  @override
  int get hashCode => Object.hash(id, name, exec, icon, iconPath);
}
