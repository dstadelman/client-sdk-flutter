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

// A peer connection that is only `disconnected` is not a reason to reconnect. WebRTC reports
// `disconnected` when ICE consent checks go unanswered for a few seconds, as on a lossy link, and
// goes back to `connected` by itself when answers come again; it reports `failed` when the path is
// gone. A reconnect on `disconnected` replaces a signal connection that still works with a new one
// that must be set up over the same lossy link. client-sdk-js and client-sdk-android reconnect on
// `failed` only, for the same reason.

@Timeout(Duration(seconds: 10))
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' show RTCPeerConnectionState;

import 'package:livekit_client/livekit_client.dart';
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late Room room;
  late MockWebSocketConnector ws;
  late List<RoomEvent> roomEvents;
  late CancelListenFunc stopListening;

  setUp(() async {
    resetMockDataChannels();
    container = E2EContainer();
    room = container.room;
    ws = container.wsConnector;
    await container.connectRoom();
    roomEvents = [];
    stopListening = room.events.listen(roomEvents.add);
  });

  tearDown(() async {
    await stopListening();
    await container.dispose();
  });

  MockPeerConnection peerConnection(String which) =>
      (which == 'subscriber' ? container.engine.subscriber! : container.engine.publisher!).pc as MockPeerConnection;

  for (final which in ['subscriber', 'publisher']) {
    test('a $which peer connection that is only disconnected for a while starts no reconnect', () async {
      final socket = ws.handlers;
      final pc = peerConnection(which);

      pc.connectionState = RTCPeerConnectionState.RTCPeerConnectionStateDisconnected;
      // Longer than the first retry delay (up to 450 ms), so a reconnect would have started.
      await Future<void>.delayed(const Duration(milliseconds: 600));
      pc.connectionState = RTCPeerConnectionState.RTCPeerConnectionStateConnected;
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(roomEvents.whereType<RoomAttemptReconnectEvent>(), isEmpty, reason: 'a reconnect started');
      expect(identical(ws.handlers, socket), isTrue, reason: 'the working signal connection was replaced');
      expect(room.connectionState, ConnectionState.connected);
    });

    test('a $which peer connection that failed starts a reconnect', () async {
      final socket = ws.handlers;

      peerConnection(which).connectionState = RTCPeerConnectionState.RTCPeerConnectionStateFailed;
      for (var i = 0; i < 200 && identical(ws.handlers, socket); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }

      expect(roomEvents.whereType<RoomAttemptReconnectEvent>(), isNotEmpty, reason: 'no reconnect started');
      expect(identical(ws.handlers, socket), isFalse, reason: 'the signal connection was not opened again');
    });
  }
}
