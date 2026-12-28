import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:denial_flutter_sdk/settings.dart';

import 't3_code_models.dart';

/// Resolved local paths for an EvilBorsch T3 Code installation.
class T3InstallPaths {
  const T3InstallPaths({
    required this.installDir,
    required this.stateDir,
    required this.serverBinPath,
    required this.launchPath,
    required this.nodeRuntimePath,
    required this.nodeIsElectron,
    this.extraNodePaths = const <String>[],
  });

  final String installDir;
  final String stateDir;
  final String serverBinPath;
  final String? launchPath;
  final String nodeRuntimePath;
  final bool nodeIsElectron;
  final List<String> extraNodePaths;

  bool get exists {
    if (File(serverBinPath).existsSync()) return true;
    final asarIdx = serverBinPath.indexOf('.asar/');
    if (asarIdx > 0) {
      return File(serverBinPath.substring(0, asarIdx + 5)).existsSync();
    }
    return false;
  }
}

/// Callback invoked when the T3 Code Effect RPC stream emits a shell or thread
/// update.
typedef T3ShellEventHandler = void Function(Map<String, dynamic> item);
typedef T3ThreadEventHandler =
    void Function(String threadId, Map<String, dynamic> item);

/// Pure `dart:io` HTTP + Effect RPC WebSocket client for the local T3 Code
/// server.
class T3CodeClient {
  static const String _protocolVersion = '2';
  static const int _defaultPort = 3773;

  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 6);

  String? _bearerToken;
  String _origin = 'http://127.0.0.1:$_defaultPort';
  WebSocket? _rpcSocket;
  StreamSubscription<dynamic>? _rpcSubscription;
  int _nextReqSeq = 1;
  final Map<String, Completer<Object?>> _pendingUnary =
      <String, Completer<Object?>>{};
  final Map<String, void Function(Object? value)> _streamHandlers =
      <String, void Function(Object? value)>{};
  String? _threadSubId;
  String? _subscribedThreadId;
  bool _disposed = false;

  String get origin => _origin;
  bool get rpcConnected =>
      _rpcSocket != null && _rpcSocket!.readyState == WebSocket.open;

  static String get homeDir =>
      Platform.environment['HOME'] ?? '/home/dmitry';

  static String expandPath(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == '~') return homeDir;
    if (trimmed.startsWith('~/')) {
      return '$homeDir/${trimmed.substring(2)}';
    }
    return trimmed;
  }

  static const String _packagedShellDir = '/opt/T3 Code (Beta)';
  static const String _packagedShellBin = '$_packagedShellDir/t3code';
  static const String _packagedAppAsar = '$_packagedShellDir/resources/app.asar';

  static String? _activeHotBundleServerBin(String stateDir) {
    final activeFile = File('$stateDir/hot-bundles/active.json');
    if (!activeFile.existsSync()) return null;
    try {
      final raw = jsonDecode(activeFile.readAsStringSync());
      if (raw is! Map) return null;
      final bundleDir = (raw['bundleDir'] as String?)?.trim() ?? '';
      if (bundleDir.isEmpty) return null;
      final serverBin = '$bundleDir/apps/server/dist/bin.mjs';
      return File(serverBin).existsSync() ? serverBin : null;
    } catch (_) {
      return null;
    }
  }

  /// Resolves the local T3 Code installation from [settings] or standard paths.
  static T3InstallPaths? discoverInstall(ShellT3CodeSettings settings) {
    final candidates = <String>[
      if (settings.installDir.trim().isNotEmpty)
        expandPath(settings.installDir),
      '$homeDir/.local/share/t3code-evilborsch',
      '$homeDir/.t3code',
    ];
    final hasPackagedShell =
        File(_packagedShellBin).existsSync() &&
        File(_packagedAppAsar).existsSync();
    for (final root in candidates) {
      final stateDir = Directory('$root/state').existsSync()
          ? '$root/state'
          : '$homeDir/.t3';
      final launch = File('$root/launch').existsSync() ? '$root/launch' : null;
      final hotServerBin = _activeHotBundleServerBin(stateDir);
      if (hotServerBin != null && hasPackagedShell) {
        return T3InstallPaths(
          installDir: root,
          stateDir: stateDir,
          serverBinPath: hotServerBin,
          launchPath: launch,
          nodeRuntimePath: _packagedShellBin,
          nodeIsElectron: true,
          extraNodePaths: const <String>[
            '$_packagedAppAsar/node_modules',
            '$_packagedShellDir/resources/node_modules',
          ],
        );
      }
      if (hasPackagedShell &&
          (launch != null || Directory(root).existsSync())) {
        return T3InstallPaths(
          installDir: root,
          stateDir: stateDir,
          serverBinPath: '$_packagedAppAsar/apps/server/dist/bin.mjs',
          launchPath: launch,
          nodeRuntimePath: _packagedShellBin,
          nodeIsElectron: true,
        );
      }
      final legacyServerBin = '$root/app/apps/server/dist/bin.mjs';
      if (!File(legacyServerBin).existsSync()) continue;
      final runtime = _findNodeRuntime(root);
      if (runtime == null) continue;
      return T3InstallPaths(
        installDir: root,
        stateDir: stateDir,
        serverBinPath: legacyServerBin,
        launchPath: launch,
        nodeRuntimePath: runtime.$1,
        nodeIsElectron: runtime.$2,
      );
    }
    if (hasPackagedShell) {
      final stateDir = '$homeDir/.t3';
      final hotServerBin = _activeHotBundleServerBin(stateDir);
      return T3InstallPaths(
        installDir: _packagedShellDir,
        stateDir: stateDir,
        serverBinPath:
            hotServerBin ?? '$_packagedAppAsar/apps/server/dist/bin.mjs',
        launchPath: _packagedShellBin,
        nodeRuntimePath: _packagedShellBin,
        nodeIsElectron: true,
        extraNodePaths: hotServerBin != null
            ? const <String>[
                '$_packagedAppAsar/node_modules',
                '$_packagedShellDir/resources/node_modules',
              ]
            : const <String>[],
      );
    }
    return null;
  }

  static (String, bool)? _findNodeRuntime(String installRoot) {
    if (File(_packagedShellBin).existsSync()) {
      return (_packagedShellBin, true);
    }
    final directElectron = <String>[
      '$installRoot/app/apps/desktop/node_modules/electron/dist/electron',
      '$installRoot/app/node_modules/electron/dist/electron',
    ];
    for (final candidate in directElectron) {
      if (File(candidate).existsSync()) {
        return (candidate, true);
      }
    }
    final pnpmDir = Directory('$installRoot/app/node_modules/.pnpm');
    if (pnpmDir.existsSync()) {
      try {
        for (final entry in pnpmDir.listSync(followLinks: false)) {
          final name = entry.path.split('/').last;
          if (!name.startsWith('electron@')) continue;
          final bin =
              '${entry.path}/node_modules/electron/dist/electron';
          if (File(bin).existsSync()) {
            return (bin, true);
          }
        }
      } catch (_) {}
    }
    for (final bin in const <String>[
      '/usr/bin/node',
      '/usr/local/bin/node',
    ]) {
      if (File(bin).existsSync()) return (bin, false);
    }
    return null;
  }

  /// Discovers the live server origin (`server-runtime.json` or port 3773).
  Future<String?> discoverRunningOrigin(T3InstallPaths paths) async {
    final runtimeFiles = <String>[
      '${paths.stateDir}/userdata/server-runtime.json',
      '${paths.stateDir}/server-runtime.json',
      '$homeDir/.t3/userdata/server-runtime.json',
    ];
    for (final filePath in runtimeFiles) {
      final file = File(filePath);
      if (!file.existsSync()) continue;
      try {
        final raw = jsonDecode(await file.readAsString());
        if (raw is Map && raw['origin'] is String) {
          final candidate = (raw['origin'] as String).trim();
          if (await _probeOrigin(candidate)) {
            _origin = candidate;
            return candidate;
          }
        }
      } catch (_) {}
    }
    const fallback = 'http://127.0.0.1:$_defaultPort';
    if (await _probeOrigin(fallback)) {
      _origin = fallback;
      return fallback;
    }
    return null;
  }

  Future<bool> _probeOrigin(String candidateOrigin) async {
    try {
      final uri = Uri.parse('$candidateOrigin/.well-known/t3/environment');
      final req = await _http.getUrl(uri).timeout(const Duration(seconds: 2));
      final res = await req.close().timeout(const Duration(seconds: 2));
      await res.drain<void>();
      return res.statusCode >= 200 && res.statusCode < 500;
    } catch (_) {
      return false;
    }
  }

  /// Resolves the Wayland/D-Bus environment needed to launch Electron GUI apps
  /// from inside `deniald` (whose own process environment omits `WAYLAND_DISPLAY`).
  static Map<String, String> _guiEnvironment() {
    final env = Map<String, String>.of(Platform.environment);
    var runtimeDir = env['XDG_RUNTIME_DIR']?.trim() ?? '';
    if (runtimeDir.isEmpty) {
      runtimeDir = '/run/user/1000';
      env['XDG_RUNTIME_DIR'] = runtimeDir;
    }
    if ((env['WAYLAND_DISPLAY']?.trim().isEmpty ?? true) &&
        Directory(runtimeDir).existsSync()) {
      try {
        final sockets = Directory(runtimeDir)
            .listSync(followLinks: false)
            .map((entry) => entry.path.split('/').last)
            .where(
              (name) =>
                  name.startsWith('wayland-') && !name.endsWith('.lock'),
            )
            .toList()
          ..sort();
        if (sockets.isNotEmpty) {
          env['WAYLAND_DISPLAY'] = sockets.first;
        }
      } catch (_) {}
    }
    if ((env['DBUS_SESSION_BUS_ADDRESS']?.trim().isEmpty ?? true) &&
        File('$runtimeDir/bus').existsSync()) {
      env['DBUS_SESSION_BUS_ADDRESS'] = 'unix:path=$runtimeDir/bus';
    }
    env['ELECTRON_OZONE_PLATFORM_HINT'] = 'auto';
    return env;
  }

  static Map<String, String> _nodeEnvironment(T3InstallPaths paths) {
    final env = <String, String>{
      ...Platform.environment,
      'T3CODE_HOME': paths.stateDir,
      if (paths.nodeIsElectron) 'ELECTRON_RUN_AS_NODE': '1',
    };
    if (paths.extraNodePaths.isNotEmpty) {
      final existing = env['NODE_PATH']?.trim() ?? '';
      final parts = <String>[
        if (existing.isNotEmpty) existing,
        ...paths.extraNodePaths,
      ];
      env['NODE_PATH'] = parts.join(':');
    }
    return env;
  }

  /// Launches T3 Code Desktop (or server) when installed but not yet running.
  Future<bool> launchT3Code(T3InstallPaths paths) async {
    try {
      if (paths.launchPath != null) {
        await _startInAppSlice(<String>[
          paths.launchPath!,
          '--ozone-platform=wayland',
        ], _guiEnvironment());
      } else {
        await _startInAppSlice(
          <String>[
            paths.nodeRuntimePath,
            paths.serverBinPath,
            'serve',
            '--base-dir',
            paths.stateDir,
            '--port',
            '$_defaultPort',
          ],
          _nodeEnvironment(paths),
        );
      }
      // Wait up to 20 s for the local server to bind.
      for (var attempt = 0; attempt < 40; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
        if (await discoverRunningOrigin(paths) != null) {
          return true;
        }
      }
    } catch (_) {}
    return false;
  }

  /// Focuses or opens the T3 Code Desktop app (optionally targeting a thread).
  Future<void> openDesktopApp(
    T3InstallPaths paths, {
    String? workspaceRoot,
  }) async {
    if (paths.launchPath == null) return;
    try {
      await _startInAppSlice(<String>[
        paths.launchPath!,
        '--ozone-platform=wayland',
        if (workspaceRoot != null && workspaceRoot.isNotEmpty) workspaceRoot,
      ], _guiEnvironment());
    } catch (_) {}
  }

  /// Starts [command] inside user app.slice so its processes never inherit
  /// deniald's protected session-*.scope (MemorySwapMax=0, CPUWeight=1000,
  /// OOM=omit).
  static Future<void> _startInAppSlice(
    List<String> command,
    Map<String, String> environment,
  ) => Process.start(
    '/usr/bin/systemd-run',
    <String>[
      '--user',
      '--scope',
      '--slice=app.slice',
      '--property=OOMPolicy=continue',
      '--property=CollectMode=inactive-or-failed',
      '--',
      ...command,
    ],
    environment: environment,
    mode: ProcessStartMode.detached,
  );

  String get _sessionTokenFilePath {
    final xdgState =
        Platform.environment['XDG_STATE_HOME'] ?? '$homeDir/.local/state';
    return '$xdgState/denial/t3-session.json';
  }

  /// Returns a valid bearer token for the local T3 Code server, minting one
  /// through T3's CLI `auth session issue` when absent or expired.
  Future<String> ensureBearerToken(
    T3InstallPaths paths, {
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh && _bearerToken != null && _bearerToken!.isNotEmpty) {
      if (await _validateToken(_bearerToken!)) {
        return _bearerToken!;
      }
    }
    if (!forceRefresh) {
      final cached = await _readCachedToken();
      if (cached != null && await _validateToken(cached)) {
        _bearerToken = cached;
        return cached;
      }
    }
    final result = await Process.run(
      paths.nodeRuntimePath,
      <String>[
        paths.serverBinPath,
        'auth',
        'session',
        'issue',
        '--base-dir',
        paths.stateDir,
        '--label',
        'Denial Shell',
        '--ttl',
        '30d',
        '--token-only',
      ],
      environment: _nodeEnvironment(paths),
    ).timeout(const Duration(seconds: 20));
    if (result.exitCode != 0) {
      throw StateError(
        'T3 Code auth failed (exit ${result.exitCode}): ${result.stderr}',
      );
    }
    final token = (result.stdout as String)
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .lastOrNull;
    if (token == null || token.isEmpty) {
      throw StateError('T3 Code auth returned an empty session token.');
    }
    _bearerToken = token;
    await _writeCachedToken(token);
    return token;
  }

  Future<bool> _validateToken(String token) async {
    try {
      final req = await _http.getUrl(Uri.parse('$_origin/api/auth/session'));
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      final res = await req.close().timeout(const Duration(seconds: 4));
      final body = await utf8.decodeStream(res);
      if (res.statusCode != 200) return false;
      final decoded = jsonDecode(body);
      return decoded is Map && decoded['authenticated'] == true;
    } catch (_) {
      return false;
    }
  }

  Future<String?> _readCachedToken() async {
    final file = File(_sessionTokenFilePath);
    if (!file.existsSync()) return null;
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is Map && decoded['token'] is String) {
        final token = (decoded['token'] as String).trim();
        return token.isEmpty ? null : token;
      }
    } catch (_) {}
    return null;
  }

  Future<void> _writeCachedToken(String token) async {
    try {
      final file = File(_sessionTokenFilePath);
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode(<String, Object>{
          'origin': _origin,
          'token': token,
          'updatedAt': DateTime.now().toUtc().toIso8601String(),
        }),
      );
      await Process.run('chmod', <String>['600', file.path]);
    } catch (_) {}
  }

  Future<Map<String, dynamic>> _httpJson(
    String method,
    String path, {
    required T3InstallPaths paths,
    Object? body,
    Map<String, String>? extraHeaders,
    bool retried = false,
  }) async {
    final token = await ensureBearerToken(paths, forceRefresh: retried);
    final uri = Uri.parse('$_origin$path');
    final req = await _http.openUrl(method, uri);
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (extraHeaders != null) {
      extraHeaders.forEach(req.headers.set);
    }
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final res = await req.close().timeout(const Duration(seconds: 15));
    final text = await utf8.decodeStream(res);
    if (res.statusCode == 401 && !retried) {
      return _httpJson(
        method,
        path,
        paths: paths,
        body: body,
        extraHeaders: extraHeaders,
        retried: true,
      );
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw HttpException(
        'T3 HTTP ${res.statusCode} on $method $path: $text',
        uri: uri,
      );
    }
    if (text.trim().isEmpty) return const <String, dynamic>{};
    final decoded = jsonDecode(text);
    return decoded is Map<String, dynamic>
        ? decoded
        : <String, dynamic>{'value': decoded};
  }

  Future<String> _mintWsTicket(T3InstallPaths paths, String use) async {
    final json = await _httpJson(
      'POST',
      '/api/auth/websocket-ticket/$use',
      paths: paths,
    );
    final ticket = json['ticket'];
    if (ticket is! String || ticket.isEmpty) {
      throw StateError('T3 server did not return a WebSocket ticket.');
    }
    return ticket;
  }

  /// Connects the persistent Effect RPC WebSocket and subscribes to the global
  /// shell stream (all projects and threads, including those opened in T3 UI).
  Future<void> connectRpc(
    T3InstallPaths paths, {
    required T3ShellEventHandler onShellItem,
    required void Function() onDisconnect,
  }) async {
    await disconnectRpc();
    final ticket = await _mintWsTicket(paths, 'rpc');
    final wsOrigin = _origin
        .replaceFirst('https://', 'wss://')
        .replaceFirst('http://', 'ws://');
    final wsUrl =
        '$wsOrigin/ws?orchestrationProtocol=$_protocolVersion&wsTicket=${Uri.encodeQueryComponent(ticket)}';
    final socket = await WebSocket.connect(
      wsUrl,
    ).timeout(const Duration(seconds: 8));
    _rpcSocket = socket;
    _rpcSubscription = socket.listen(
      _handleRpcFrame,
      onError: (_) => _handleRpcClosed(onDisconnect),
      onDone: () => _handleRpcClosed(onDisconnect),
      cancelOnError: false,
    );

    // Subscribe to the live shell projection stream.
    _sendStreamRequest(
      'orchestration.subscribeShell',
      const <String, Object>{},
      (value) {
        if (value is Map<String, dynamic>) {
          onShellItem(value);
        } else if (value is Map) {
          onShellItem(Map<String, dynamic>.from(value));
        }
      },
    );
  }

  void _handleRpcClosed(void Function() onDisconnect) {
    final socket = _rpcSocket;
    _rpcSocket = null;
    _threadSubId = null;
    _subscribedThreadId = null;
    _streamHandlers.clear();
    for (final pending in _pendingUnary.values) {
      if (!pending.isCompleted) {
        pending.completeError(StateError('T3 WebSocket closed.'));
      }
    }
    _pendingUnary.clear();
    if (socket != null && !_disposed) {
      onDisconnect();
    }
  }

  Future<void> disconnectRpc() async {
    _threadSubId = null;
    _subscribedThreadId = null;
    _streamHandlers.clear();
    await _rpcSubscription?.cancel();
    _rpcSubscription = null;
    final socket = _rpcSocket;
    _rpcSocket = null;
    if (socket != null) {
      try {
        await socket.close();
      } catch (_) {}
    }
  }

  void _handleRpcFrame(dynamic raw) {
    if (raw is! String) return;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return;
    }
    if (decoded is List) {
      for (final item in decoded) {
        if (item is Map) {
          _dispatchRpcMessage(Map<String, dynamic>.from(item));
        }
      }
    } else if (decoded is Map) {
      _dispatchRpcMessage(Map<String, dynamic>.from(decoded));
    }
  }

  void _dispatchRpcMessage(Map<String, dynamic> msg) {
    final tag = msg['_tag'];
    if (tag == 'Ping') {
      _sendRpcJson(const <String, Object>{'_tag': 'Pong'});
      return;
    }
    if (tag == 'Pong') return;
    final reqId = msg['requestId']?.toString();
    if (reqId == null) return;

    if (tag == 'Chunk') {
      final handler = _streamHandlers[reqId];
      final values = msg['values'];
      if (handler != null && values is List) {
        for (final value in values) {
          handler(value);
        }
      }
      // Effect RpcServer requires an Ack to emit subsequent stream chunks.
      _sendRpcJson(<String, Object>{'_tag': 'Ack', 'requestId': reqId});
      return;
    }

    if (tag == 'Exit') {
      _streamHandlers.remove(reqId);
      final completer = _pendingUnary.remove(reqId);
      if (completer == null || completer.isCompleted) return;
      final exit = msg['exit'];
      if (exit is Map && exit['_tag'] == 'Success') {
        completer.complete(exit['value']);
      } else {
        completer.completeError(
          StateError('T3 RPC error: ${jsonEncode(exit)}'),
        );
      }
    }
  }

  void _sendRpcJson(Map<String, Object?> payload) {
    final socket = _rpcSocket;
    if (socket == null || socket.readyState != WebSocket.open) return;
    socket.add(jsonEncode(payload));
  }

  String _sendStreamRequest(
    String tag,
    Map<String, Object?> payload,
    void Function(Object? value) onValue,
  ) {
    final id = 'denial-${_nextReqSeq++}';
    _streamHandlers[id] = onValue;
    _sendRpcJson(<String, Object?>{
      '_tag': 'Request',
      'id': id,
      'tag': tag,
      'payload': payload,
      'headers': const <Object>[],
    });
    return id;
  }

  Future<Object?> callRpc(
    String tag,
    Map<String, Object?> payload, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (!rpcConnected) {
      throw StateError('Not connected to T3 Code RPC.');
    }
    final id = 'denial-${_nextReqSeq++}';
    final completer = Completer<Object?>();
    _pendingUnary[id] = completer;
    _sendRpcJson(<String, Object?>{
      '_tag': 'Request',
      'id': id,
      'tag': tag,
      'payload': payload,
      'headers': const <Object>[],
    });
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pendingUnary.remove(id);
        throw TimeoutException('T3 RPC $tag timed out');
      },
    );
  }

  /// Subscribes to real-time updates for a single thread (replacing any
  /// previous thread subscription).
  void subscribeThread(
    String? threadId,
    T3ThreadEventHandler onEvent,
  ) {
    if (_subscribedThreadId == threadId && _threadSubId != null) {
      return;
    }
    if (_threadSubId != null) {
      final oldId = _threadSubId!;
      _threadSubId = null;
      _subscribedThreadId = null;
      _streamHandlers.remove(oldId);
      _sendRpcJson(<String, Object>{
        '_tag': 'Interrupt',
        'requestId': oldId,
      });
    }
    if (threadId == null || !rpcConnected) return;
    _subscribedThreadId = threadId;
    _threadSubId = _sendStreamRequest(
      'orchestration.subscribeThread',
      <String, Object>{'threadId': threadId},
      (value) {
        if (value is Map<String, dynamic>) {
          onEvent(threadId, value);
        } else if (value is Map) {
          onEvent(threadId, Map<String, dynamic>.from(value));
        }
      },
    );
  }

  /// Fetches available harnesses (provider instances) and their models.
  Future<List<T3ProviderOption>> fetchProviders() async {
    final result = await callRpc('server.getConfig', const <String, Object>{});
    if (result is! Map) return const <T3ProviderOption>[];
    final providersRaw = result['providers'];
    if (providersRaw is! List) return const <T3ProviderOption>[];
    final parsed = <T3ProviderOption>[];
    for (final entry in providersRaw) {
      if (entry is! Map) continue;
      final instanceId = entry['instanceId']?.toString() ?? '';
      final driver = entry['driver']?.toString() ?? instanceId;
      if (instanceId.isEmpty) continue;
      final displayName =
          (entry['displayName']?.toString().trim().isNotEmpty ?? false)
          ? entry['displayName'].toString().trim()
          : instanceId;
      final enabled = entry['enabled'] != false;
      final status = entry['status']?.toString() ?? 'ready';
      final ready = status == 'ready' || status == 'warning';
      final models = <T3ModelOption>[];
      String? defaultModelFromList;
      final rawModels = entry['models'];
      if (rawModels is List) {
        for (final m in rawModels) {
          if (m is! Map) continue;
          final slug = m['slug']?.toString() ?? '';
          if (slug.isEmpty) continue;
          final name = (m['name']?.toString().trim().isNotEmpty ?? false)
              ? m['name'].toString().trim()
              : slug;
          if (m['isDefault'] == true && defaultModelFromList == null) {
            defaultModelFromList = slug;
          }
          models.add(T3ModelOption(slug: slug, name: name));
        }
      }
      final defaultModel =
          entry['defaultModel']?.toString() ?? defaultModelFromList;
      parsed.add(
        T3ProviderOption(
          instanceId: instanceId,
          driver: driver,
          displayName: displayName,
          enabled: enabled,
          ready: ready,
          models: models,
          defaultModel: defaultModel,
        ),
      );
    }
    return parsed;
  }

  /// Fetches a thread's detailed projection via Effect RPC
  /// (`orchestration.getThreadProjection`).
  Future<Map<String, dynamic>?> fetchThreadProjection(String threadId) async {
    if (!rpcConnected) return null;
    try {
      final result = await callRpc(
        'orchestration.getThreadProjection',
        <String, Object>{'threadId': threadId},
        timeout: const Duration(seconds: 12),
      );
      if (result is Map<String, dynamic>) return result;
      if (result is Map) return Map<String, dynamic>.from(result);
    } catch (_) {}
    return null;
  }

  /// Ensures a T3 Code project exists for [workspaceRoot] (defaults to `~`),
  /// returning its `projectId`.
  Future<String> ensureProjectForWorkspace(
    T3InstallPaths paths,
    String workspaceRoot,
    List<T3ProjectInfo> knownProjects,
  ) async {
    final target = expandPath(workspaceRoot);
    for (final project in knownProjects) {
      if (project.workspaceRoot == target) return project.id;
    }
    // Check live project list via HTTP before creating.
    try {
      final snapshot = await _httpJson('GET', '/api/projects', paths: paths);
      final projects = snapshot['projects'];
      if (projects is List) {
        for (final p in projects) {
          if (p is Map && p['workspaceRoot']?.toString() == target) {
            final id = p['id']?.toString();
            if (id != null && id.isNotEmpty) return id;
          }
        }
      }
    } catch (_) {}

    final projectId = _newId('proj');
    final title = target == homeDir ? '~' : target.split('/').last;
    await _httpJson(
      'POST',
      '/api/projects/mutate',
      paths: paths,
      body: <String, Object>{
        'type': 'project.create',
        'commandId': _newId('cmd'),
        'projectId': projectId,
        'title': title.isEmpty ? 'Home' : title,
        'workspaceRoot': target,
      },
    );
    return projectId;
  }

  /// Launches a new T3 Code thread in [projectId] with bypass permissions
  /// (`full-access`) and dispatches [prompt].
  Future<String> launchThread({
    required String projectId,
    required String prompt,
    required String providerDriver,
    required String providerInstanceId,
    required String model,
  }) async {
    final trimmed = prompt.trim();
    final title = trimmed.length > 60
        ? '${trimmed.substring(0, 57).trim()}...'
        : trimmed;
    final result = await callRpc('orchestration.launchThread', <String, Object>{
      'commandId': _newId('cmd'),
      'projectId': projectId,
      'title': title.isEmpty ? 'Voice prompt' : title,
      'generateTitle': true,
      'modelSelection': <String, Object>{
        'provider': providerDriver,
        'instanceId': providerInstanceId,
        'model': model,
      },
      'runtimeMode': 'full-access',
      'interactionMode': 'default',
      'workspaceStrategy': const <String, Object>{'type': 'root'},
      'initialMessage': <String, Object>{
        'messageId': _newId('msg'),
        'text': trimmed,
        'attachments': const <Object>[],
      },
    });
    if (result is Map && result['threadId'] is String) {
      return result['threadId'] as String;
    }
    throw StateError('T3 launchThread returned unexpected response: $result');
  }

  /// Sends a follow-up user message to an existing thread.
  Future<void> sendMessageToThread({
    required String threadId,
    required String prompt,
  }) async {
    await callRpc('orchestration.dispatchCommand', <String, Object>{
      'type': 'message.dispatch',
      'commandId': _newId('cmd'),
      'threadId': threadId,
      'messageId': _newId('msg'),
      'text': prompt.trim(),
      'attachments': const <Object>[],
      'dispatchMode': const <String, Object>{'type': 'start_immediately'},
    });
  }

  /// Interrupts the active run on [threadId].
  Future<void> interruptRun({
    required String threadId,
    required String runId,
  }) async {
    await callRpc('orchestration.dispatchCommand', <String, Object>{
      'type': 'run.interrupt',
      'commandId': _newId('cmd'),
      'threadId': threadId,
      'runId': runId,
      'reason': 'Stopped from Denial Dynamic Island',
    });
  }

  static String _newId(String prefix) {
    final now = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final rand = math.Random.secure().nextInt(1 << 30).toRadixString(36);
    return '$prefix-$now-$rand';
  }

  Future<void> dispose() async {
    _disposed = true;
    await disconnectRpc();
    _http.close(force: true);
  }
}
