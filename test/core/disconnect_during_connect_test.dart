// Copyright 2026 LiveKit, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

// disconnect() and Room.dispose() end a connect() that still runs, whatever it waits for: it
// fails at once, tries no other region, and leaves no socket or peer connection open, also not one
// that is ready only later. The same for a reconnect that still runs.

@Timeout(Duration(seconds: 10))
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/support/http_client.dart';
import 'package:livekit_client/src/support/region_url_provider.dart';
import 'package:livekit_client/src/support/websocket.dart';
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';

const cloudUri = 'wss://test.livekit.cloud';
const token = 'token';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late Room room;
  late MockWebSocketConnector ws;

  final peerConnections = <MockPeerConnection>[];

  // When set, a peer connection is ready only once it completes.
  Future<void>? peerConnectionGate;

  // What the validate request and the region lookup answer.
  late Future<http.Response> Function(http.Request request) answer;

  setUp(() {
    resetMockDataChannels();
    peerConnections.clear();
    peerConnectionGate = null;
    container = E2EContainer(
      peerConnectionCreate: (Map<String, dynamic> configuration, [Map<String, dynamic>? constraints]) async {
        await peerConnectionGate;
        final pc = await MockPeerConnection.create(configuration, constraints ?? const {});
        peerConnections.add(pc as MockPeerConnection);
        return pc;
      },
    );
    room = container.room;
    ws = container.wsConnector;
    answer = (_) async => http.Response('success', 200);
    sdkHttpClientFactoryForTesting = (_) => MockClient((request) => answer(request));
    // Another region is there to try.
    room.regionUrlProviderForTesting = RegionUrlProvider(url: cloudUri, token: token)
      ..setServerReportedRegions(
        lk_rtc.RegionSettings()
          ..regions.add(
            lk_rtc.RegionInfo()
              ..region = 'other'
              ..url = 'wss://other.livekit.cloud',
          ),
      );
  });

  tearDown(() async {
    sdkHttpClientFactoryForTesting = null;
    await container.dispose();
  });

  /// Lets everything that can go on without a timer of the SDK go on.
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 100));

  /// Expects that [connecting] fails well before any of the SDK's 10 s waits is over.
  Future<void> expectEnded(Future<void> connecting) =>
      expectLater(connecting.timeout(const Duration(seconds: 1)), throwsA(isA<ConnectException>()));

  for (final (name, close) in [
    ('disconnect()', () => room.disconnect()),
    ('dispose()', () async => await room.dispose()),
  ]) {
    test('$name while the socket opens closes the socket that opens later', () async {
      final handshake = Completer<void>();
      ws.connectGate = handshake.future;
      final ended = expectEnded(room.connect(cloudUri, token));
      await settle();

      await close();
      await ended;
      handshake.complete();
      await settle();

      expect(ws.sockets, hasLength(1), reason: 'no other region is tried');
      expect(ws.sockets.single.isDisposed, isTrue, reason: 'the server would keep it as a participant');
      expect(room.connectionState, ConnectionState.disconnected);
    });

    test('$name while it waits for the join response ends the connect', () async {
      final ended = expectEnded(room.connect(cloudUri, token));
      await settle();
      expect(ws.sockets, hasLength(1));

      await close();
      await ended;
      await settle();

      expect(ws.sockets, hasLength(1), reason: 'no other region is tried');
      expect(ws.sockets.single.isDisposed, isTrue);
      expect(room.connectionState, ConnectionState.disconnected);
    });

    test('$name during the region lookup does not connect to another region', () async {
      final lookup = Completer<http.Response>();
      room.regionUrlProviderForTesting = RegionUrlProvider(url: cloudUri, token: token);
      answer = (request) =>
          request.url.path.contains('regions') ? lookup.future : Future.value(http.Response('success', 200));
      ws.connectError = WebSocketException('first region down');
      ws.connectErrorOnce = true;
      final ended = expectEnded(room.connect(cloudUri, token));
      await settle();

      await close();
      await ended;
      lookup.complete(
        http.Response('{"regions":[{"region":"other","url":"wss://other.livekit.cloud","distance":"1"}]}', 200),
      );
      await settle();

      expect(ws.sockets, isEmpty);
      expect(room.connectionState, ConnectionState.disconnected);
    });
  }

  test('disconnect() reports one disconnect for the connect it ends', () async {
    final reasons = <DisconnectReason?>[];
    final listener = room.createListener()..on<RoomDisconnectedEvent>((event) => reasons.add(event.reason));
    final ended = expectEnded(room.connect(cloudUri, token));
    await settle();

    await room.disconnect();
    await ended;
    await settle();
    await listener.dispose();

    expect(reasons, [DisconnectReason.clientInitiated]);
  });

  test('the room connects again after disconnect() ended a connect', () async {
    final ended = expectEnded(room.connect(cloudUri, token));
    await settle();
    await room.disconnect();
    await ended;

    await container.connectRoom();
    expect(room.connectionState, ConnectionState.connected);
  });

  test('disconnect() while the peer connections are made closes the ones that are ready later', () async {
    final events = <RoomEvent>[];
    final cancel = room.events.listen(events.add);
    final made = Completer<void>();
    peerConnectionGate = made.future;
    final ended = expectEnded(room.connect(cloudUri, token));
    await settle();
    await container.answerJoin();
    await settle();

    await room.disconnect();
    await ended;
    made.complete();
    await settle();
    await cancel();

    expect(peerConnections, isNotEmpty);
    expect(peerConnections.where((pc) => !pc.closed), isEmpty, reason: 'nothing else would close them');
    expect(container.engine.publisher, isNull);
    expect(container.engine.subscriber, isNull);
    expect(room.localParticipant, isNull);
    expect(events.whereType<RoomConnectedEvent>(), isEmpty);
    expect(events.whereType<RoomDisconnectedEvent>(), hasLength(1));

    peerConnectionGate = null;
    await container.connectRoom();
    expect(room.connectionState, ConnectionState.connected);
  });

  test('disconnect() while a resume opens its socket closes the socket that opens later', () async {
    await container.connectRoom();
    final handshake = Completer<void>();
    ws.connectGate = handshake.future;
    ws.onDispose();
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(isResumeUri(ws.uri!), isTrue);

    await room.disconnect();
    handshake.complete();
    await settle();

    expect(ws.sockets, hasLength(2), reason: 'the first connection, and the resume');
    expect(ws.sockets.last.isDisposed, isTrue, reason: 'the server would keep the person in the room');
    expect(room.connectionState, ConnectionState.disconnected);
  });

  test('disconnect() while a full reconnect opens its socket closes the socket that opens later', () async {
    await container.connectRoom();
    final handshake = Completer<void>();
    ws.connectGate = handshake.future;
    container.engine.setFullReconnectOnNext(true);
    ws.onDispose();
    await Future<void>.delayed(const Duration(milliseconds: 500));

    await room.disconnect();
    handshake.complete();
    await settle();

    expect(ws.sockets, hasLength(2), reason: 'the first connection, and the reconnect');
    expect(ws.sockets.last.isDisposed, isTrue);
    expect(room.connectionState, ConnectionState.disconnected);
  });
}
