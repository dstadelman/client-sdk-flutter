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

// A network that goes away takes the messages with it that were sent just before: the SDK sees the
// loss of its signal connection only later. What was asked of a track then (enabled, its size)
// never reached the server, and a resume keeps the server's old settings.

@Timeout(Duration(seconds: 10))
library;

import 'package:flutter_test/flutter_test.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import '../mock/e2e_container.dart';
import '../mock/mediastream_mock.dart';
import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late E2EContainer container;
  late Room room;
  late MockWebSocketConnector ws;

  setUp(() async {
    resetMockDataChannels();
    container = E2EContainer();
    room = container.room;
    ws = container.wsConnector;
    await container.connectRoom();
  });

  tearDown(() async {
    await container.dispose();
  });

  /// A video of the remote participant `bob`, subscribed unless [subscribed] is false.
  Future<RemoteTrackPublication> remoteVideo({bool subscribed = true}) async {
    ws.onData(
      lk_rtc.SignalResponse(
        update: lk_rtc.ParticipantUpdate(
          participants: [
            lk_models.ParticipantInfo(
              sid: 'bob_sid',
              identity: 'bob',
              state: lk_models.ParticipantInfo_State.ACTIVE,
              tracks: [
                lk_models.TrackInfo(
                  sid: 'TR_video',
                  name: 'camera',
                  type: lk_models.TrackType.VIDEO,
                  source: lk_models.TrackSource.CAMERA,
                ),
              ],
            ),
          ],
        ),
      ).writeToBuffer(),
    );
    for (var i = 0; i < 100 && room.remoteParticipants['bob'] == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final publication = room.remoteParticipants['bob']!.trackPublications['TR_video']!;
    if (subscribed) {
      final stream = FakeMediaStream('stream');
      final track = FakeMediaStreamTrack(id: 'TR_video', kind: 'video');
      await stream.addTrack(track);
      await publication.updateTrack(RemoteVideoTrack(TrackSource.camera, stream, track));
    }
    return publication;
  }

  List<lk_rtc.UpdateTrackSettings> settingsIn(Iterable<List<int>> messages) => [
    for (final request in messages.map(lk_rtc.SignalRequest.fromBuffer))
      if (request.hasTrackSetting()) request.trackSetting,
  ];

  /// The signal connection is lost, and the SDK resumes over a new one. Returns the track settings
  /// that the server got over that one.
  Future<List<lk_rtc.UpdateTrackSettings>> resume() async {
    final old = ws.handlers;
    ws.onDispose();
    for (var i = 0; i < 300 && identical(ws.handlers, old); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(isResumeUri(ws.uri!), isTrue);
    final reconnected = room.events.waitFor<RoomReconnectedEvent>(duration: const Duration(seconds: 5));
    ws.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
    await reconnected;
    return settingsIn(ws.sockets.last.sent);
  }

  test('a resume sends the settings of a subscribed track again', () async {
    final video = await remoteVideo();
    await video.disable();
    // The network is gone from here on, and nothing says so yet.
    await video.setVideoQuality(VideoQuality.LOW);
    await video.enable();

    final arrived = await resume();
    expect(arrived, isNotEmpty, reason: 'the server still has the track disabled');
    expect(arrived.last.trackSids, ['TR_video']);
    expect(arrived.last.disabled, isFalse);
    expect(arrived.last.quality, lk_models.VideoQuality.LOW);
  });

  test('and nothing for a track that is not subscribed', () async {
    await remoteVideo(subscribed: false);
    expect(await resume(), isEmpty);
  });
}
