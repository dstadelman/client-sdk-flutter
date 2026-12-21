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

// A room in a call resumes at once when the device moves to another type of network, or has a
// network again after it had none. The signal connection and the candidate pairs of the old network
// can stay silent for up to 15 seconds before anything else reports them. A retry that waits out
// its delay runs at once. The same network reported again is no change: the platform sends the
// current value to each new listener, and the Android emulator repeats its Wi-Fi every few seconds.

@Timeout(Duration(seconds: 15))
library;

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/signal_client.dart';
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';
import 'signal_client_test.dart' show exampleUri, token;

const _wifi = [ConnectivityResult.wifi];
const _wifiVpn = [ConnectivityResult.wifi, ConnectivityResult.vpn];
const _mobile = [ConnectivityResult.mobile];
const _none = [ConnectivityResult.none];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('SignalClient', () {
    late SignalClient client;
    late List<SignalConnectivityChangedEvent> changes;

    setUp(() {
      client = SignalClient(MockWebSocketConnector().connect);
      changes = [];
      client.events.on<SignalConnectivityChangedEvent>(changes.add);
    });

    tearDown(() async {
      await client.dispose();
    });

    test('reports a change of the set of network types, and nothing else', () async {
      client
        // the first value known is no change
        ..handleConnectivityChanged(List.of(_wifi))
        // the same value in another list
        ..handleConnectivityChanged(List.of(_wifi))
        ..handleConnectivityChanged(List.of(_wifiVpn))
        // the same types in another order
        ..handleConnectivityChanged(List.of(_wifiVpn.reversed))
        ..handleConnectivityChanged(List.of(_none))
        ..handleConnectivityChanged(List.of(_none))
        ..handleConnectivityChanged(List.of(_mobile));
      await Future<void>.delayed(const Duration(milliseconds: 10));

      expect(changes.map((change) => change.state), [_wifiVpn, _none, _mobile]);
      expect(changes.map((change) => change.oldState), [_wifi, _wifiVpn.reversed.toList(), _none]);
    });
  });

  group('a room', () {
    late E2EContainer container;
    late Room room;
    late MockWebSocketConnector ws;
    late List<RoomEvent> roomEvents;

    setUp(() {
      resetMockDataChannels();
      container = E2EContainer();
      room = container.room;
      ws = container.wsConnector;
      roomEvents = [];
    });

    tearDown(() async {
      await container.dispose();
    });

    void report(List<ConnectivityResult> types) => container.client.handleConnectivityChanged(List.of(types));

    Future<void> connect() async {
      await container.connectRoom();
      room.events.listen(roomEvents.add);
      // the network the room connected over
      report(_wifi);
    }

    /// Waits until the SDK opens a signal socket other than [previous]. Returns its URI, or null if
    /// none opened in [maxWaitMs].
    Future<Uri?> newSocket(Object? previous, {int maxWaitMs = 2000}) async {
      for (var i = 0; i < maxWaitMs ~/ 10 && identical(ws.handlers, previous); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      return identical(ws.handlers, previous) ? null : ws.uri;
    }

    Future<void> answerResume() async {
      final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
      ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
      await reconnected;
    }

    Future<void> expectResumeAtOnce(Object? previous) async {
      final sinceChange = Stopwatch()..start();
      final uri = await newSocket(previous);
      expect(uri, isNotNull, reason: 'the network change started no reconnect');
      expect(sinceChange.elapsed, lessThan(const Duration(seconds: 1)));
      expect(isResumeUri(uri!), isTrue, reason: 'a network change must resume, not re-join');
      // not a peer connection failure, which the server takes as an ICE failure
      expect(reconnectReasonOf(uri), lk_models.ReconnectReason.RR_SIGNAL_DISCONNECTED);

      await answerResume();
      expect(roomEvents.whereType<RoomReconnectingEvent>(), isEmpty, reason: 'the session was re-joined');
    }

    test('a move to another type of network resumes at once', () async {
      await connect();
      final socket = ws.handlers;

      report(_mobile);

      await expectResumeAtOnce(socket);
    });

    test('a VPN that comes up resumes at once', () async {
      await connect();
      final socket = ws.handlers;

      report(_wifiVpn);

      await expectResumeAtOnce(socket);
    });

    test('the same network reported again starts nothing', () async {
      await connect();
      final socket = ws.handlers;

      for (var i = 0; i < 4; i++) {
        report(_wifi);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));

      expect(identical(ws.handlers, socket), isTrue, reason: 'the working signal connection was replaced');
      expect(roomEvents.whereType<RoomAttemptReconnectEvent>(), isEmpty, reason: 'a reconnect started');
    });

    test('a lost network starts nothing, and its return resumes at once', () async {
      await connect();
      final socket = ws.handlers;

      report(_none);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(identical(ws.handlers, socket), isTrue, reason: 'a loss alone started a reconnect');
      expect(roomEvents.whereType<RoomAttemptReconnectEvent>(), isEmpty);

      // the same Wi-Fi comes back
      report(_wifi);

      await expectResumeAtOnce(socket);
    });

    test('a network change while a reconnect runs starts no second one', () async {
      await connect();
      final socket = ws.handlers;
      // the signal connection drops, and the resume dials
      ws.onDispose();
      expect(await newSocket(socket), isNotNull);
      final resumeSocket = ws.handlers;

      report(_mobile);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(identical(ws.handlers, resumeSocket), isTrue, reason: 'the network change replaced the running resume');

      await answerResume();
      expect(roomEvents.whereType<RoomAttemptReconnectEvent>().map((event) => event.attempt), [1]);
    });

    test('a network change while a retry waits out its delay runs the retry at once', () async {
      await connect();
      // every dial fails, so the retries back off
      ws.connectError = Exception('dial failed');
      final third = room.events.waitFor<RoomAttemptReconnectEvent>(
        filter: (event) => event.attempt == 3,
        duration: const Duration(seconds: 5),
      );
      ws.onDispose();

      // the third attempt waits 1200 ms, give or take half
      expect((await third).nextRetryDelaysInMs, greaterThanOrEqualTo(600));
      final dial = ws.dialOptions;
      final sinceChange = Stopwatch()..start();

      report(_mobile);

      for (var i = 0; i < 100 && identical(ws.dialOptions, dial); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(identical(ws.dialOptions, dial), isFalse, reason: 'the retry never ran');
      expect(
        sinceChange.elapsed,
        lessThan(const Duration(milliseconds: 400)),
        reason: 'the retry waited out its delay',
      );
    });

    test('a network change before the room is in a call starts nothing', () async {
      final connecting = room.connect(exampleUri, token, connectOptions: testConnectOptions());
      // the signal connection is up, the join is not answered yet
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final socket = ws.handlers;
      expect(socket, isNotNull);

      report(_wifi);
      report(_mobile);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(identical(ws.handlers, socket), isTrue, reason: 'the connect was replaced by a resume');

      await container.answerJoin();
      await connecting;
      expect(room.connectionState, ConnectionState.connected);
    });

    test('a network change after the room disconnected starts nothing', () async {
      await connect();
      await room.disconnect();
      final sockets = ws.sockets.length;

      report(_mobile);
      await Future<void>.delayed(const Duration(milliseconds: 400));

      expect(ws.sockets.length, sockets, reason: 'a closed room reconnected');
    });
  });
}
