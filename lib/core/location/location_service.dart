import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

typedef PositionStreamFactory =
    Stream<Position> Function(LocationSettings settings);

class LocationService {
  LocationService({PositionStreamFactory? positionStream})
    : _positionStream =
          positionStream ??
          ((settings) =>
              Geolocator.getPositionStream(locationSettings: settings));

  final PositionStreamFactory _positionStream;

  /// O geolocator mantém um único stream de posição por app: quem abre
  /// primeiro define a configuração e os demais recebem o mesmo stream. Por
  /// isso todo acompanhamento (mapa da rota e posição ao vivo) passa por
  /// aqui, e a troca para o modo de segundo plano reabre a fonte.
  late final StreamController<Position> _positions =
      StreamController<Position>.broadcast(
        onListen: _connect,
        onCancel: _disconnect,
      );
  StreamSubscription<Position>? _source;
  int _generation = 0;
  bool _background = false;

  /// Acompanhamento com a tela apagada (rota em andamento): no Android
  /// mantém o serviço com notificação fixa; no iOS, as atualizações em
  /// segundo plano.
  bool get backgroundTracking => _background;

  Future<Position> currentPosition({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      throw const LocationServiceDisabledException();
    }

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      throw const PermissionDeniedException('Permissão de localização negada.');
    }

    // getCurrentPosition solicita uma leitura nova; getLastKnownPosition nao e
    // usado aqui para que uma confirmacao nunca reaproveite cache antigo.
    return Geolocator.getCurrentPosition(
      locationSettings: LocationSettings(
        accuracy: LocationAccuracy.best,
        timeLimit: timeout,
      ),
    );
  }

  /// Posições do GPS, compartilhadas entre quem estiver ouvindo.
  ///
  /// Se a fonte terminou (GPS desligado e religado), um novo pedido a
  /// reabre para todos.
  Stream<Position> watchPosition() {
    ensureListening();
    return _positions.stream;
  }

  /// Reabre a fonte quando há quem ouça e ela terminou.
  void ensureListening() {
    if (_positions.hasListener && _source == null) _connect();
  }

  Future<void> setBackgroundTracking(bool enabled) async {
    if (_background == enabled) return;
    _background = enabled;
    if (!_positions.hasListener) return;
    await _disconnect();
    if (_positions.hasListener) _connect();
  }

  void _connect() {
    if (_source != null) return;
    final generation = ++_generation;
    try {
      _source = _positionStream(settingsFor(background: _background)).listen(
        _positions.add,
        onError: _positions.addError,
        onDone: () {
          if (generation == _generation) _source = null;
        },
      );
    } catch (error) {
      _positions.addError(error);
    }
  }

  Future<void> _disconnect() async {
    _generation++;
    final source = _source;
    _source = null;
    await source?.cancel();
  }

  static LocationSettings settingsFor({
    required bool background,
    TargetPlatform? platform,
  }) {
    // Com a rota em andamento a posição vai à central a cada 10 s mesmo
    // parado: sem filtro de distância e com intervalo fixo.
    final distanceFilter = background ? 0 : 10;
    switch (platform ?? (kIsWeb ? null : defaultTargetPlatform)) {
      case TargetPlatform.android:
        return AndroidSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: distanceFilter,
          intervalDuration: background ? const Duration(seconds: 5) : null,
          foregroundNotificationConfig: background
              ? const ForegroundNotificationConfig(
                  notificationTitle: 'Rota em andamento',
                  notificationText:
                      'Sua localização está sendo enviada à central.',
                  notificationChannelName: 'Localização em rota',
                  notificationIcon: AndroidResource(
                    name: 'ic_stat_delivery',
                    defType: 'drawable',
                  ),
                  // Sem o wake lock o aparelho dorme com a tela apagada e as
                  // posições chegam todas juntas quando ele acorda.
                  enableWakeLock: true,
                  setOngoing: true,
                )
              : null,
        );
      case TargetPlatform.iOS:
        return AppleSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: distanceFilter,
          activityType: ActivityType.automotiveNavigation,
          pauseLocationUpdatesAutomatically: false,
          allowBackgroundLocationUpdates: background,
          showBackgroundLocationIndicator: background,
        );
      default:
        return LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: distanceFilter,
        );
    }
  }
}
