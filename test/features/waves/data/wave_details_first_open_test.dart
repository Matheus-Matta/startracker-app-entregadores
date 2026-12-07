import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:star_tracker/core/network/api_failure.dart';
import 'package:star_tracker/core/network/offline_deadline.dart';
import 'package:star_tracker/features/delivery/data/active_wave_service.dart';
import 'package:star_tracker/features/waves/data/route_snapshot_store.dart';
import 'package:star_tracker/features/waves/data/wave_service.dart';

import '../../../support/fake_delivery_server.dart';

/// Carga aberta pela primeira vez no aparelho, com o servidor demorando mais
/// que o prazo curto das leituras: o detalhe dava "não foi possível carregar"
/// a cada "Tentar novamente", com sinal, porque o prazo de 8 s valia para as
/// seis consultas juntas mesmo sem cópia nenhuma para mostrar no lugar.
void main() {
  late Directory directory;
  late FakeDeliveryServer server;
  late TestDevice app;

  const item = WaveListItem(
    waveId: 10,
    routeId: 20,
    routeNumber: 'W10-S1',
    status: 'released',
    plannedDistanceMeters: 0,
    plannedStart: null,
    createdAt: null,
  );

  setUp(() async {
    OfflineDeadline.read = const Duration(milliseconds: 200);
    directory = await Directory.systemTemp.createTemp('wave_first_open');
    server = FakeDeliveryServer()..waveStatus = 'released';
    app = TestDevice(server, directory);
    await app.boot();
  });

  tearDown(() async {
    OfflineDeadline.read = const Duration(seconds: 8);
    OfflineDeadline.firstRead = const Duration(seconds: 30);
    app.dispose();
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  /// Servidor responde, mas só depois do prazo curto.
  void slowServer() {
    final hold = Completer<void>();
    server.holdRouteReads = hold;
    Timer(const Duration(milliseconds: 600), () {
      server.holdRouteReads = null;
      hold.complete();
    });
  }

  List<String> detailReads(int from) => [
    for (final path in server.seenPaths.skip(from))
      if (path.startsWith('GET /api/v1/delivery/waves/') ||
          path.startsWith('GET /api/v1/delivery/pedidos-wave/'))
        path,
  ];

  test('a carga abre com uma requisição só', () async {
    final before = server.seenPaths.length;

    final details = await app.waves.getWaveDetails(item);

    expect(detailReads(before), ['GET /api/v1/delivery/waves/10/detalhe/']);
    expect(details.routeId, 20);
    expect(details.orders.map((order) => order.stopId), containsAll([31, 32]));
    expect(details.pickup.total, 2);
    // A conferência que veio junto fica no aparelho para abrir sem sinal.
    server.online = false;
    expect((await app.waves.getPickupProgress(10)).total, 2);
  });

  test('servidor antigo, sem /detalhe/: volta às consultas separadas', () async {
    server.detailBundle = false;

    final first = await app.waves.getWaveDetails(item);
    final before = server.seenPaths.length;
    final second = await app.waves.getWaveDetails(item);

    expect(first.orders.map((order) => order.stopId), containsAll([31, 32]));
    expect(second.pickup.total, 2);
    // Na mesma sessão não insiste no endpoint que não existe.
    expect(
      detailReads(before),
      isNot(contains('GET /api/v1/delivery/waves/10/detalhe/')),
    );
    expect(detailReads(before), contains('GET /api/v1/delivery/waves/10/'));
  });

  test('rota refeita pela operação vem no /detalhe/', () async {
    server.replacementRoute = 30;

    expect((await app.waves.getWaveDetails(item)).routeId, 30);
  });

  test('sem cópia, servidor lento: a carga abre em vez de dar erro', () async {
    slowServer();

    final details = await app.waves.getWaveDetails(item);

    expect(details.routeId, 20);
    expect(details.orders, isNotEmpty);
    expect(details.pickup.total, 2);
  });

  test('com cópia, servidor lento: abre pela cópia no prazo curto', () async {
    await app.waves.getWaveDetails(item);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final hang = Completer<void>();
    addTearDown(hang.complete);
    server.hang = hang;

    final details = await app.waves
        .getWaveDetails(item)
        .timeout(const Duration(seconds: 2));

    expect(details.orders, isNotEmpty);
  });

  test('conferência sem sinal não derruba a carga que tem a rota salva', () async {
    await app.routes.getRoute(20);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    server.online = false;

    final details = await app.waves.getWaveDetails(item);

    expect(details.routeId, 20);
    expect(details.orders.map((order) => order.stopId), containsAll([31, 32]));
  });

  test('sem cópia e sem sinal: erro claro, sem esperar o prazo longo', () async {
    server.online = false;

    final watch = Stopwatch()..start();
    final error = await app.waves
        .getWaveDetails(item)
        .then<Object?>((_) => null, onError: (Object error) => error);

    expect(
      error is WaveOfflineException || isOfflineError(error!),
      isTrue,
      reason: '$error',
    );
    expect(
      describeFailure(error),
      matches(RegExp('sem conexão', caseSensitive: false)),
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
  });

  test('tela inicial sem cópia, servidor lento: mostra a carga ativa', () async {
    final service = ActiveWaveService(
      app.client,
      store: RouteSnapshotStore(
        baseDirectory: () async => directory,
        folder: 'active_wave_first',
        prefix: 'routes',
      ),
    );
    slowServer();

    final wave = await service.getActiveWave();

    expect(wave?.routeId, 20);
  });

  test('o prazo longo ainda tem fim quando nada responde', () async {
    OfflineDeadline.firstRead = const Duration(milliseconds: 400);
    final hang = Completer<void>();
    addTearDown(hang.complete);
    server.hang = hang;

    await expectLater(
      app.waves.getWaveDetails(item).timeout(const Duration(seconds: 3)),
      throwsA(
        predicate(
          (Object error) =>
              error is! WaveServiceException ||
                      error is WaveOfflineException
                  ? RegExp(
                      'demorou|sem conexão',
                      caseSensitive: false,
                    ).hasMatch(describeFailure(error))
                  : false,
          'erro de prazo/sem sinal com mensagem legível',
        ),
      ),
    );
  });
}
