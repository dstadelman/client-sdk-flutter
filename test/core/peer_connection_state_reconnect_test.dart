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

// Which peer connection states start a reconnect.
//
// A peer connection that is only `disconnected` is not a reason to reconnect. WebRTC reports
// `disconnected` when ICE consent checks go unanswered for a few seconds, as on a lossy link, and
// goes back to `connected` by itself when answers come again; it reports `failed` when the path is
// gone. A reconnect on `disconnected` replaces a signal connection that still works with a new one
// that must be set up over the same lossy link. client-sdk-js and client-sdk-android reconnect on
// `failed` only, for the same reason.

@Timeout(Duration(seconds: 15))
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCPeerConnectionState;

import 'package:livekit_client/livekit_client.dart';
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';

const _connected = RTCPeerConnectionState.RTCPeerConnectionStateConnected;
const _disconnected = RTCPeerConnectionState.RTCPeerConnectionStateDisconnected;
const _failed = RTCPeerConnectionState.RTCPeerConnectionStateFailed;
const _closed = RTCPeerConnectionState.RTCPeerConnectionStateClosed;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

  Future<void> connect({required bool singlePeerConnection}) async {
    await container.connectRoom(singlePeerConnection: singlePeerConnection);
    room.events.listen(roomEvents.add);
  }

  /// Waits until the SDK opens a signal socket other than [previous]. Returns its URI, or null if
  /// none opened in [maxWaitMs].
  Future<Uri?> newSocket(Object? previous, {int maxWaitMs = 2000}) async {
    for (var i = 0; i < maxWaitMs ~/ 10 && identical(ws.handlers, previous); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    return identical(ws.handlers, previous) ? null : ws.uri;
  }

  MockPeerConnection subscriberPc() => container.engine.subscriber!.pc as MockPeerConnection;
  MockPeerConnection publisherPc() => container.engine.publisher!.pc as MockPeerConnection;

  Future<void> expectNoReconnectFor(MockPeerConnection Function() pc) async {
    final socket = ws.handlers;

    pc().connectionState = _disconnected;
    // Longer than the delay before a first reconnect attempt (at most 150 ms), so one would have
    // started.
    await Future<void>.delayed(const Duration(milliseconds: 600));
    pc().connectionState = _connected;
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(roomEvents.whereType<RoomAttemptReconnectEvent>(), isEmpty, reason: 'a reconnect started');
    expect(identical(ws.handlers, socket), isTrue, reason: 'the working signal connection was replaced');
    expect(room.connectionState, ConnectionState.connected);
  }

  Future<void> expectReconnectOn(MockPeerConnection Function() pc, RTCPeerConnectionState state) async {
    final socket = ws.handlers;

    pc().connectionState = state;

    expect(await newSocket(socket), isNotNull, reason: 'the signal connection was not opened again');
    expect(roomEvents.whereType<RoomAttemptReconnectEvent>(), isNotEmpty, reason: 'no reconnect started');
  }

  group('two peer connections', () {
    for (final which in ['subscriber', 'publisher']) {
      MockPeerConnection pc() => which == 'subscriber' ? subscriberPc() : publisherPc();

      test('a $which that is only disconnected for a while starts no reconnect', () async {
        await connect(singlePeerConnection: false);
        await expectNoReconnectFor(pc);
      });

      test('a $which that failed starts a reconnect', () async {
        await connect(singlePeerConnection: false);
        await expectReconnectOn(pc, _failed);
      });

      test('a $which that closed starts a reconnect', () async {
        await connect(singlePeerConnection: false);
        await expectReconnectOn(pc, _closed);
      });
    }
  });

  group('one peer connection', () {
    setUp(() => connect(singlePeerConnection: true));

    test('a peer connection that is only disconnected for a while starts no reconnect', () async {
      await expectNoReconnectFor(publisherPc);
    });

    test('a peer connection that failed starts a reconnect', () async {
      await expectReconnectOn(publisherPc, _failed);
    });

    test('a peer connection that closed starts a reconnect', () async {
      await expectReconnectOn(publisherPc, _closed);
    });
  });
}
