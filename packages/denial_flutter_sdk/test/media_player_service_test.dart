import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:denial_flutter_sdk/src/services/media_player_backend.dart';
import 'package:flutter_test/flutter_test.dart';

/// Плеер MPRIS на тестовой шине: ничего не играет, пока его не запустят.
class _Player extends DBusObject {
  _Player() : super(DBusObjectPath('/org/mpris/MediaPlayer2'));

  static const _playerInterface = 'org.mpris.MediaPlayer2.Player';
  String _status = 'Stopped';

  @override
  Future<DBusMethodResponse> getAllProperties(String interface) async =>
      DBusGetAllPropertiesResponse(
        interface == _playerInterface
            ? {
                'PlaybackStatus': DBusString(_status),
                'Metadata': DBusDict.stringVariant({
                  'xesam:title': const DBusString('test video'),
                }),
                'CanPlay': const DBusBoolean(true),
                'CanPause': const DBusBoolean(true),
              }
            : {'Identity': const DBusString('Video Player')},
      );

  Future<void> play() async {
    _status = 'Playing';
    await emitPropertiesChanged(
      _playerInterface,
      changedProperties: {'PlaybackStatus': DBusString(_status)},
    );
  }
}

void main() {
  test('a player that starts playing after it appeared is seen at once, '
      'not at the next minute scan', () async {
    final server = DBusServer();
    final temp = await Directory.systemTemp.createTemp('mpris-test');
    final address = await server.listenAddress(DBusAddress.unix(dir: temp));
    final playerBus = DBusClient(address);
    final service = MediaPlayerService(client: DBusClient(address));
    addTearDown(() async {
      await service.dispose();
      await playerBus.close();
      await server.close();
      await temp.delete(recursive: true);
    });
    await service.start();

    // Плеер появился остановленным (Showtime, Zen до первого видео).
    final player = _Player();
    await playerBus.registerObject(player);
    await playerBus.requestName('org.mpris.MediaPlayer2.test');
    await service.refresh();
    expect(service.current.playing, isFalse);

    final playing = service.snapshots.firstWhere((state) => state.playing);
    await player.play();
    final state = await playing.timeout(const Duration(seconds: 5));
    expect(state.identity, 'Video Player');
    expect(state.title, 'test video');
  });
}
