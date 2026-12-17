import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:star_tracker/core/location/live_location_reporter.dart';
import 'package:star_tracker/core/location/location_service.dart';

import '../../support/fake_delivery_server.dart';

const secret = 'segredo-do-webhook-com-mais-de-32-caracteres';
const token = 'token-do-servidor-app-entregas';

Position fix(
  double lat,
  double lon, {
  DateTime? at,
  double speed = 5,
  double accuracy = 6.25,
}) => Position(
  latitude: lat,
  longitude: lon,
  timestamp: at ?? DateTime.utc(2026, 12, 15, 12),
  accuracy: accuracy,
  altitude: 0,
  altitudeAccuracy: 0,
  heading: 92.34,
  headingAccuracy: 0,
  speed: speed,
  speedAccuracy: 0,
);

/// GPS de mentira: registra com que configuração cada fonte foi aberta.
class FakeGps {
  final List<LocationSettings> opened = [];
  StreamController<Position>? current;
  int cancels = 0;

  Stream<Position> open(LocationSettings settings) {
    opened.add(settings);
    final controller = StreamController<Position>(onCancel: () => cancels++);
    current = controller;
    return controller.stream;
  }

  void emit(Position position) => current?.add(position);
}

void main() {
  late Directory directory;
  late FakeDeliveryServer server;
  late TestDevice app;
  late FakeGps gps;
  late LocationService location;
  late LiveLocationReporter reporter;
  int? routeInProgress;
  String? imei;

  LiveLocationReporter reporterWith({
    Future<bool> Function()? permissionGranted,
    String webhookSecret = secret,
  }) => LiveLocationReporter(
    app.client,
    location: location,
    routeInProgress: () async => routeInProgress,
    imei: () async => imei,
    webhookSecret: webhookSecret,
    trackerToken: token,
    webhookDio: Dio(BaseOptions(baseUrl: 'https://api.example.test'))
      ..httpClientAdapter = server,
    interval: const Duration(milliseconds: 40),
    recheck: const Duration(hours: 1),
    permissionGranted: permissionGranted ?? () async => true,
    clock: () => DateTime.utc(2026, 12, 15, 12, 0, 3),
    random: Random(7),
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('live_location');
    server = FakeDeliveryServer();
    app = TestDevice(server, directory);
    await app.boot();
    gps = FakeGps();
    location = LocationService(positionStream: gps.open);
    routeInProgress = null;
    imei = 'app-entregador-7';
    reporter = reporterWith();
  });

  tearDown(() async {
    await reporter.stop();
    app.dispose();
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  Future<void> settle([int ms = 120]) =>
      Future<void>.delayed(Duration(milliseconds: ms));

  test('sem rota em andamento não liga o GPS nem envia nada', () async {
    reporter.start();
    await settle();
    expect(reporter.trackingRouteId, isNull);
    expect(gps.opened, isEmpty);
    expect(server.liveLocations, isEmpty);
  });

  test('com rota em andamento envia a posição mais recente a cada intervalo, '
      'em modo de segundo plano', () async {
    routeInProgress = 20;
    reporter.start();
    await settle(20);
    expect(reporter.trackingRouteId, 20);
    expect(location.backgroundTracking, isTrue);
    gps.emit(fix(-22.9, -43.2));
    gps.emit(fix(-22.91, -43.21));
    await settle(150);

    expect(server.liveLocations.length, greaterThanOrEqualTo(2));
    final sent = server.liveLocations.last;
    expect(sent['tipo'], 'location');
    expect(sent['imei'], 'app-entregador-7');
    expect(sent['token'], token);
    expect(sent['dados'], {
      'datetime': '2026-12-15T12:00:00.000Z',
      'lat': -22.91,
      'lon': -43.21,
      'speed': 18.0,
      'course': 92.3,
      'gps_fixed': true,
    });
  });

  test('assina o corpo exato como o /webhook/ingest confere', () async {
    routeInProgress = 20;
    reporter.start();
    await settle(20);
    gps.emit(fix(-22.9, -43.2));
    await settle(80);

    final sent = server.liveLocations.last;
    final headers = sent['_headers'] as Map<String, dynamic>;
    final timestamp = headers['X-Webhook-Timestamp'] as String;
    final nonce = headers['X-Webhook-Nonce'] as String;
    expect(
      timestamp,
      '${DateTime.utc(2026, 12, 15, 12, 0, 3).millisecondsSinceEpoch ~/ 1000}',
    );
    expect(nonce, matches(RegExp(r'^[A-Za-z0-9_-]{16,128}$')));
    final expected = Hmac(sha256, utf8.encode(secret)).convert(
      utf8.encode('$timestamp.$nonce.POST./webhook/ingest.${sent['_body']}'),
    );
    expect(headers['X-Webhook-Signature'], 'sha256=$expected');
    // Cada envio leva um nonce novo (o servidor recusa repetido).
    final nonces = server.liveLocations
        .map((item) => (item['_headers'] as Map)['X-Webhook-Nonce'])
        .toSet();
    expect(nonces.length, server.liveLocations.length);
  });

  test('sem IMEI do portal ou sem segredo não liga o GPS', () async {
    routeInProgress = 20;
    imei = null;
    reporter.start();
    await settle(50);
    expect(reporter.trackingRouteId, isNull);
    expect(gps.opened, isEmpty);

    final unsigned = reporterWith(webhookSecret: '');
    imei = 'app-entregador-7';
    unsigned.start();
    await settle(50);
    expect(unsigned.trackingRouteId, isNull);
    expect(gps.opened, isEmpty);
    await unsigned.stop();

    // O portal ligou o equipamento: a próxima conferência já envia.
    await reporter.evaluate();
    expect(reporter.trackingRouteId, 20);
  });

  test('leitura imprecisa não é enviada', () async {
    routeInProgress = 20;
    reporter.start();
    await settle(20);
    gps.emit(fix(-22.9, -43.2, accuracy: 900));
    await settle(100);
    expect(server.liveLocations, isEmpty);
  });

  test('rota encerrada desliga o envio e o modo de segundo plano', () async {
    routeInProgress = 20;
    reporter.start();
    await settle(20);
    gps.emit(fix(-22.9, -43.2));
    await settle(80);
    expect(server.liveLocations, isNotEmpty);

    routeInProgress = null;
    await reporter.evaluate();
    final sentBefore = server.liveLocations.length;
    await settle(150);
    expect(reporter.trackingRouteId, isNull);
    expect(location.backgroundTracking, isFalse);
    expect(gps.cancels, 1);
    expect(server.liveLocations.length, sentBefore);
  });

  test('a rota iniciada no aparelho liga o envio sem esperar a conferência '
      'periódica', () async {
    server.routeStatus = 'released';
    await app.routes.getRoute(20);
    reporter.start();
    await settle(20);
    expect(reporter.trackingRouteId, isNull);

    routeInProgress = 20;
    // Iniciar a rota grava a ação na fila; a fila avisa o reporter.
    server.online = false;
    await app.routes.startRoute(20);
    await settle(700);
    expect(reporter.trackingRouteId, 20);
  });

  test('sem sinal descarta a posição e envia a atual quando voltar', () async {
    routeInProgress = 20;
    reporter.start();
    await settle(20);
    server.online = false;
    gps.emit(fix(-22.9, -43.2));
    await settle(100);
    expect(server.liveLocations, isEmpty);
    expect(app.client.offlineRequests.pendingCount, 0);

    gps.emit(fix(-22.95, -43.25));
    server.online = true;
    await settle(100);
    expect(server.liveLocations.last['dados']['lat'], -22.95);
  });

  test('sem permissão de localização não liga o GPS', () async {
    routeInProgress = 20;
    final denied = reporterWith(permissionGranted: () async => false)..start();
    await settle(50);
    expect(denied.trackingRouteId, isNull);
    expect(gps.opened, isEmpty);
    await denied.stop();
  });

  group('LocationService', () {
    test('o mapa e o envio ao vivo dividem uma única fonte; o modo de '
        'segundo plano reabre a fonte com a nova configuração', () async {
      final map = <Position>[];
      final live = <Position>[];
      final mapSubscription = location.watchPosition().listen(map.add);
      expect(gps.opened.length, 1);

      await location.setBackgroundTracking(true);
      final liveSubscription = location.watchPosition().listen(live.add);
      expect(gps.opened.length, 2, reason: 'reaberta em segundo plano');
      gps.emit(fix(-22.9, -43.2));
      await settle(10);
      expect(map, hasLength(1));
      expect(live, hasLength(1));

      // O mapa sai (tela apagada): o envio ao vivo segue recebendo.
      await mapSubscription.cancel();
      gps.emit(fix(-22.91, -43.2));
      await settle(10);
      expect(live, hasLength(2));
      await liveSubscription.cancel();
      expect(gps.cancels, 2);
    });

    test('configuração de segundo plano por plataforma', () {
      final android =
          LocationService.settingsFor(
                background: true,
                platform: TargetPlatform.android,
              )
              as AndroidSettings;
      expect(android.foregroundNotificationConfig, isNotNull);
      expect(android.foregroundNotificationConfig!.enableWakeLock, isTrue);
      expect(android.distanceFilter, 0);
      expect(
        (LocationService.settingsFor(
                  background: false,
                  platform: TargetPlatform.android,
                )
                as AndroidSettings)
            .foregroundNotificationConfig,
        isNull,
      );

      final ios =
          LocationService.settingsFor(
                background: true,
                platform: TargetPlatform.iOS,
              )
              as AppleSettings;
      expect(ios.allowBackgroundLocationUpdates, isTrue);
      expect(ios.pauseLocationUpdatesAutomatically, isFalse);
      expect(
        (LocationService.settingsFor(
                  background: false,
                  platform: TargetPlatform.iOS,
                )
                as AppleSettings)
            .allowBackgroundLocationUpdates,
        isFalse,
      );
    });
  });

  group('WaveService.routeInProgressId', () {
    test('rota em andamento na lista do servidor', () async {
      await app.waves.getWaves(page: 1, refresh: true);
      expect(await app.waves.routeInProgressId(), 20);
    });

    test(
      'rota liberada não conta; iniciada no aparelho (sem sinal) conta',
      () async {
        server.routeStatus = 'released';
        await app.waves.getWaves(page: 1, refresh: true);
        await app.routes.getRoute(20);
        expect(await app.waves.routeInProgressId(), isNull);

        server.online = false;
        await app.routes.startRoute(20);
        expect(await app.waves.routeInProgressId(), 20);
      },
    );

    test('rota concluída no aparelho deixa de contar', () async {
      await app.waves.getWaves(page: 1, refresh: true);
      final route = await app.routes.getRoute(20);
      server.online = false;
      for (final stop in route.stops) {
        await app.routes.complete(submissionFor(stop));
      }
      expect(await app.waves.routeInProgressId(), isNull);
    });
  });
}
