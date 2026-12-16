import 'dart:async';

import 'package:dio/dio.dart';
import 'package:geolocator/geolocator.dart';

import '../network/api_client.dart';
import 'location_service.dart';

/// Envia a posição do entregador à central a cada [interval] enquanto ele
/// tem uma rota em andamento — é o que move o entregador no mapa ao vivo.
///
/// Só a posição mais recente importa: sem sinal o envio é descartado (não
/// entra na fila offline nem no histórico de falhas) e o próximo leva a
/// posição atual. Com a rota em andamento o GPS fica em modo de segundo
/// plano, então o envio continua com a tela apagada.
class LiveLocationReporter {
  LiveLocationReporter(
    this.apiClient, {
    required this.location,
    required this.routeInProgress,
    this.interval = const Duration(seconds: 10),
    this.recheck = const Duration(minutes: 1),
    Future<bool> Function()? permissionGranted,
    DateTime Function()? clock,
  }) : _permissionGranted = permissionGranted ?? _hasPermission,
       _clock = clock ?? DateTime.now;

  static const endpoint = '/api/v1/delivery/localizacao/';

  final ApiClient apiClient;
  final LocationService location;

  /// Rota em andamento no aparelho (sem ir à rede), ou `null`.
  final Future<int?> Function() routeInProgress;
  final Duration interval;

  /// De quanto em quanto tempo confere se a rota começou ou terminou, além
  /// das mudanças na fila de envio (iniciar rota, baixas).
  final Duration recheck;
  final Future<bool> Function() _permissionGranted;
  final DateTime Function() _clock;

  bool _started = false;
  bool _evaluating = false;
  bool _evaluateAgain = false;
  bool _sending = false;
  int? _routeId;
  Position? _latest;
  StreamSubscription<Position>? _positions;
  StreamSubscription<Object?>? _queueEvents;
  Timer? _sendTimer;
  Timer? _recheckTimer;
  Timer? _debounce;

  /// Rota sendo acompanhada agora (`null`: GPS da central desligado).
  int? get trackingRouteId => _positions == null ? null : _routeId;

  void start() {
    if (_started) return;
    _started = true;
    _queueEvents = apiClient.offlineRequests.events.listen(
      (_) => routeMayHaveChanged(),
    );
    _recheckTimer = Timer.periodic(recheck, (_) => unawaited(evaluate()));
    unawaited(evaluate());
  }

  Future<void> stop() async {
    _started = false;
    _debounce?.cancel();
    _recheckTimer?.cancel();
    _recheckTimer = null;
    await _queueEvents?.cancel();
    _queueEvents = null;
    await _stopTracking();
  }

  /// Algo pode ter iniciado ou encerrado a rota: confere em instantes.
  void routeMayHaveChanged() {
    if (!_started) return;
    _debounce?.cancel();
    _debounce = Timer(
      const Duration(milliseconds: 500),
      () => unawaited(evaluate()),
    );
  }

  /// Liga ou desliga o envio conforme a rota em andamento.
  Future<void> evaluate() async {
    if (!_started) return;
    if (_evaluating) {
      _evaluateAgain = true;
      return;
    }
    _evaluating = true;
    try {
      int? routeId;
      try {
        routeId = await routeInProgress();
      } catch (_) {
        // Leitura local falhou: mantém o que estava.
        routeId = _routeId;
      }
      if (!_started) return;
      if (routeId == null) {
        await _stopTracking();
      } else {
        await _startTracking(routeId);
      }
    } finally {
      _evaluating = false;
      if (_evaluateAgain) {
        _evaluateAgain = false;
        unawaited(evaluate());
      }
    }
  }

  Future<void> _startTracking(int routeId) async {
    _routeId = routeId;
    if (_positions != null) return;
    // A permissão é pedida pelo mapa da rota; aqui só se confere. Sem ela,
    // a próxima conferência tenta de novo.
    bool granted;
    try {
      granted = await _permissionGranted();
    } catch (_) {
      granted = false;
    }
    if (!granted || !_started || _positions != null) return;
    await location.setBackgroundTracking(true);
    _positions = location.watchPosition().listen(
      (position) => _latest = position,
      onError: (Object _) {},
    );
    _sendTimer = Timer.periodic(interval, (_) => unawaited(sendLatest()));
  }

  Future<void> _stopTracking() async {
    _routeId = null;
    _latest = null;
    _sendTimer?.cancel();
    _sendTimer = null;
    final positions = _positions;
    _positions = null;
    await positions?.cancel();
    await location.setBackgroundTracking(false);
  }

  /// Envia a posição mais recente. Devolve `true` se o servidor recebeu.
  Future<bool> sendLatest() async {
    // GPS desligado e religado: a fonte terminou e precisa ser reaberta.
    location.ensureListening();
    final position = _latest;
    final routeId = _routeId;
    if (position == null || routeId == null || _sending) return false;
    _sending = true;
    try {
      await apiClient.dio.post<dynamic>(
        endpoint,
        data: payloadFor(position, routeId: routeId, sentAt: _clock()),
        options: Options(
          // Um envio preso no 4G não pode segurar os próximos por minutos.
          sendTimeout: interval,
          receiveTimeout: interval,
          extra: const {
            ApiClient.noFailureLog: true,
            ApiClient.noReadRetry: true,
          },
        ),
      );
      return true;
    } catch (_) {
      return false;
    } finally {
      _sending = false;
    }
  }

  static Map<String, dynamic> payloadFor(
    Position position, {
    required int routeId,
    required DateTime sentAt,
  }) {
    // iOS informa -1 quando não sabe a velocidade/direção.
    final speed = position.speed;
    final heading = position.heading;
    return {
      'lat': position.latitude,
      'lon': position.longitude,
      if (position.accuracy > 0) 'accuracy': _round(position.accuracy),
      if (speed.isFinite && speed >= 0)
        'speed_kmh': _round((speed * 3.6).clamp(0, 400)),
      if (heading.isFinite && heading >= 0 && heading <= 360)
        'course': _round(heading),
      'recorded_at': position.timestamp.toUtc().toIso8601String(),
      'sent_at': sentAt.toUtc().toIso8601String(),
      'route_id': routeId,
    };
  }

  static double _round(num value) => (value * 10).roundToDouble() / 10;

  static Future<bool> _hasPermission() async {
    final permission = await Geolocator.checkPermission();
    return permission == LocationPermission.whileInUse ||
        permission == LocationPermission.always;
  }
}
