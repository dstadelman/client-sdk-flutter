---
livekit_client: patch
---

`Room.disconnect()` and `Room.dispose()` end a connect or reconnect that is still running, so a room that was left does not join the server afterwards
