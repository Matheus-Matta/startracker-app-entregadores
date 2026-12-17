import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:geolocator/geolocator.dart';

import '../network/api_client.dart';
import 'location_service.dart';

/// Envia a posição do entregador à central a cada [interval] enquanto ele
/// tem uma rota em andamento — é o que move o entregador no mapa ao vivo.
///
/// Usa o `/webhook/ingest` do Star Tracker, o mesmo dos rastreadores: o
/// celular do entregador é um equipamento com rastreador cadastrado no
/// portal, e o IMEI dele vem em `delivery_config.live_location`. Sem IMEI,
/// segredo ou token o envio fica desligado (nem liga o GPS).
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
    required this.imei,
    required this.webhookSecret,
    required this.trackerToken,
    Dio? webhookDio,
    this.interval = const Duration(seconds: 10),
    this.recheck = const Duration(minutes: 1),
    Future<bool> Function()? permissionGranted,
    DateTime Function()? clock,
    Random? random,
  }) : _permissionGranted = permissionGranted ?? _hasPermission,
       _clock = clock ?? DateTime.now,
       _random = random ?? Random.secure(),
       _dio =
           webhookDio ??
           Dio(BaseOptions(baseUrl: apiClient.dio.options.baseUrl));

  static const endpoint = '/webhook/ingest';

  /// Leitura pior que isso (GPS indoor, posição por antena) faria o
  /// entregador "saltar" no mapa: não é enviada.
  static const maxAccuracyMeters = 150.0;

  final ApiClient apiClient;
  final LocationService location;

  /// Rota em andamento no aparelho (sem ir à rede), ou `null`.
  final Future<int?> Function() routeInProgress;

  /// IMEI do rastreador do celular do entregador, ou `null` sem cadastro.
  final Future<String?> Function() imei;

  /// `WEBHOOK_SECRET` do servidor: assina cada envio (HMAC-SHA256).
  final String webhookSecret;

  /// Token do servidor rastreador "App Entregas" (`ServerToken`).
  final String trackerToken;
  final Duration interval;

  /// De quanto em quanto tempo confere se a rota começou ou terminou, além
  /// das mudanças na fila de envio (iniciar rota, baixas).
  final Duration recheck;
  final Future<bool> Function() _permissionGranted;
  final DateTime Function() _clock;
  final Random _random;

  /// Sem passar pelo [ApiClient]: um 401 do webhook não é sessão vencida.
  final Dio _dio;

  bool _started = false;
  bool _evaluating = false;
  bool _evaluateAgain = false;
  bool _sending = false;
  int? _routeId;
  String? _imei;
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
      String? deviceImei;
      try {
        routeId = await routeInProgress();
        deviceImei = (await imei())?.trim();
      } catch (_) {
        // Leitura local falhou: mantém o que estava.
        routeId = _routeId;
        deviceImei = _imei;
      }
      if (!_started) return;
      final configured =
          deviceImei != null &&
          deviceImei.isNotEmpty &&
          webhookSecret.isNotEmpty &&
          trackerToken.isNotEmpty;
      if (routeId == null || !configured) {
        await _stopTracking();
      } else {
        _imei = deviceImei;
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
    _imei = null;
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
    final deviceImei = _imei;
    if (position == null || deviceImei == null || _sending) return false;
    if (position.accuracy > maxAccuracyMeters) return false;
    _sending = true;
    try {
      final body = jsonEncode(
        payloadFor(position, imei: deviceImei, token: trackerToken),
      );
      await _dio.post<dynamic>(
        endpoint,
        data: body,
        options: Options(
          contentType: Headers.jsonContentType,
          headers: signatureHeaders(
            secret: webhookSecret,
            path: _signedPath(),
            body: body,
            now: _clock(),
            nonce: _nonce(),
          ),
          // Um envio preso no 4G não pode segurar os próximos por minutos.
          sendTimeout: interval,
          receiveTimeout: interval,
        ),
      );
      return true;
    } catch (_) {
      return false;
    } finally {
      _sending = false;
    }
  }

  /// Corpo do `/webhook/ingest` (`tipo: location`).
  static Map<String, dynamic> payloadFor(
    Position position, {
    required String imei,
    required String token,
  }) {
    // iOS informa -1 quando não sabe a velocidade/direção.
    final speed = position.speed;
    final heading = position.heading;
    return {
      'tipo': 'location',
      'imei': imei,
      'token': token,
      'dados': {
        // Hora da leitura do GPS: leitura velha não move o entregador.
        'datetime': position.timestamp.toUtc().toIso8601String(),
        'lat': position.latitude,
        'lon': position.longitude,
        if (speed.isFinite && speed >= 0)
          'speed': _round((speed * 3.6).clamp(0, 400)),
        if (heading.isFinite && heading >= 0 && heading <= 360)
          'course': _round(heading),
        'gps_fixed': true,
      },
    };
  }

  /// Headers HMAC do webhook: `{timestamp}.{nonce}.POST.{path}.{corpo}`.
  static Map<String, String> signatureHeaders({
    required String secret,
    required String path,
    required String body,
    required DateTime now,
    required String nonce,
  }) {
    final timestamp = (now.millisecondsSinceEpoch ~/ 1000).toString();
    final message = utf8.encode('$timestamp.$nonce.POST.$path.$body');
    final digest = Hmac(sha256, utf8.encode(secret)).convert(message);
    return {
      'X-Webhook-Timestamp': timestamp,
      'X-Webhook-Nonce': nonce,
      'X-Webhook-Signature': 'sha256=$digest',
    };
  }

  /// Caminho que o servidor vê (a assinatura inclui o prefixo da URL base).
  String _signedPath() {
    final base = Uri.parse(_dio.options.baseUrl).path;
    return '${base.replaceFirst(RegExp(r'/$'), '')}$endpoint';
  }

  String _nonce() => List.generate(
    32,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  static double _round(num value) => (value * 10).roundToDouble() / 10;

  static Future<bool> _hasPermission() async {
    final permission = await Geolocator.checkPermission();
    return permission == LocationPermission.whileInUse ||
        permission == LocationPermission.always;
  }
}
