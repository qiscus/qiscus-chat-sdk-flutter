# 2.4.0

- refactor realtime into three adapters (`mqtt`, `sync`, `phoenix`) behind a
  `RealtimeCoordinator`. `sync` is always on; `mqtt` and `phoenix` are push
  adapters chosen from `/sdk/config`. For `phoenix`/`unknown` without
  `realtime_url`, MQTT is used only when `enable_realtime` is true and the
  broker is not `realtime-disabled.invalid`, otherwise sync only.
  `QiscusSDK.mqtt` is deprecated
- phoenix wire spec rev 2: backoff 1, 2, 5, 10, 30 s x 0.5..1.0 (200..5000 ms
  after a live socket closes), 10 s socket/token timeouts, `realtime_token`
  403 stops the reconnect loop and emits `QError(statusCode: 403)` on
  `realtimeErrors$`, `bye` handling, room join refusal reasons, own typing
  echo dropped, tokens redacted from SDK logs, config reload retry 2, 5, 10,
  30, 60 s
- online presence and custom room events now work in `phoenix` and `both`
  mode (they were no-ops with one `QError` per feature in `phoenix`).
  Presence: `subscribeUserOnlinePresence(id)` joins `presence:<id>` and the
  gateway `presence` push (`user`, `online`, `ts`) is mapped to the
  existing `onUserOnlinePresence` stream (`QUserPresence`, `lastSeen` =
  `ts`); `unsubscribeUserOnlinePresence` leaves it. A join refused with
  `presence_disabled` is not retried on that socket and raises no error.
  `publishOnlinePresence` is a no-op in `phoenix` (the gateway derives
  presence from `user:me`) and publishes on MQTT only in `both`; in `both`
  the same state seen on both transports within 3 s is delivered once.
  Custom events (same flow as sdk-js): `publishCustomEvent` pushes
  `custom_event` `{data}` on `room:<id>`; it never throws for gateway
  failures (`too_large`, `rate_limited`, `bad_payload`, `unavailable`,
  `unsupported` are only logged). If the room is not joined yet the event is
  queued (max 10 per room, oldest dropped, one push per 200 ms, 5 s TTL) and
  the room is joined for it, then released once the queue is empty (the room
  stays joined while a chat room or a custom event subscription uses it). In
  `both` it is sent on both transports and is not queued for the gateway.
  `subscribeCustomEvent` yields the map the peer published (the gateway's
  `{sender, data}` is unwrapped to `data`); in `both` a copy from the other
  transport is dropped (key: room + canonical JSON of the data, 5 s). The
  custom event and presence subscriptions are kept across a transport change
  (`phoenix` <-> `mqtt`/`both`) and the same stream keeps delivering. A
  `room_left` from the gateway drops that room's custom event subscription.
  Presence channels are joined one at a time (SPEC 4.4); after
  `presence_disabled` no more presence joins until the next socket. In
  `phoenix` mode custom events need the gateway flag
  (`CUSTOM_EVENTS_ENABLED`): when the gateway answers `unsupported` the app
  is told once per SDK instance on `realtimeErrors# 2.4.0

- refactor realtime into three adapters (`mqtt`, `sync`, `phoenix`) behind a
  `RealtimeCoordinator`. `sync` is always on; `mqtt` and `phoenix` are push
  adapters chosen from `/sdk/config`. For `phoenix`/`unknown` without
  `realtime_url`, MQTT is used only when `enable_realtime` is true and the
  broker is not `realtime-disabled.invalid`, otherwise sync only.
  `QiscusSDK.mqtt` is deprecated
- phoenix wire spec rev 2: backoff 1, 2, 5, 10, 30 s x 0.5..1.0 (200..5000 ms
  after a live socket closes), 10 s socket/token timeouts, `realtime_token`
  403 stops the reconnect loop and emits `QError(statusCode: 403)` on
  `realtimeErrors$`, `bye` handling, room join refusal reasons, own typing
  echo dropped, tokens redacted from SDK logs, config reload retry 2, 5, 10,
  30, 60 s
- online presence and custom room events now work in `phoenix` and `both`
  mode (they were no-ops with one `QError` per feature in `phoenix`).
  Presence: `subscribeUserOnlinePresence(id)` joins `presence:<id>` and the
  gateway `presence` push (`user`, `online`, `ts`) is mapped to the
  existing `onUserOnlinePresence` stream (`QUserPresence`, `lastSeen` =
  `ts`); `unsubscribeUserOnlinePresence` leaves it. A join refused with
  `presence_disabled` is not retried on that socket and raises no error.
  `publishOnlinePresence` is a no-op in `phoenix` (the gateway derives
  presence from `user:me`) and publishes on MQTT only in `both`; in `both`
  the same state seen on both transports within 3 s is delivered once.
  Custom events (same flow as sdk-js): `publishCustomEvent` pushes
  `custom_event` `{data}` on `room:<id>`; it never throws for gateway
  failures (`too_large`, `rate_limited`, `bad_payload`, `unavailable`,
  `unsupported` are only logged). If the room is not joined yet the event is
  queued (max 10 per room, oldest dropped, one push per 200 ms, 5 s TTL) and
  the room is joined for it, then released once the queue is empty (the room
  stays joined while a chat room or a custom event subscription uses it). In
  `both` it is sent on both transports and is not queued for the gateway.
  `subscribeCustomEvent` yields the map the peer published (the gateway's
  `{sender, data}` is unwrapped to `data`); in `both` a copy from the other
  transport is dropped (key: room + canonical JSON of the data, 5 s). The
  custom event and presence subscriptions are kept across a transport change
  (`phoenix` <-> `mqtt`/`both`) and the same stream keeps delivering. A
  `room_left` from the gateway drops that room's custom event subscription.
 (a `QError`, no room or
  user ids); `publishCustomEvent` still completes normally. No notice in
  `both`/`mqtt`. `mqtt` mode behaviour is unchanged

- add opt-in qismo-realtime (Phoenix Channels) transport. `/sdk/config` may
  now return `realtime_transport` (`mqtt` | `both` | `phoenix`) and
  `realtime_url`. A missing or unknown value means `mqtt`: behaviour is
  unchanged, no realtime token is requested and Phoenix is never connected.
  `both` keeps MQTT and Phoenix connected at the same time (messages are
  deduplicated by id, other events by topic and payload); `phoenix` connects
  Phoenix only. The gateway events `transport_changed` (reloads `/config` and
  switches `mqtt` <-> `both` <-> `phoenix` without restart), `resync` (REST
  sync after a random jitter) and `room_left` are handled, and the socket
  reconnects with exponential backoff (1s, x2, 30s cap) and a fresh token.
  The Phoenix client is a small hand written V2 serializer on `dart:io`
  `WebSocket`: no new dependency and no SDK constraint change
- `phoenix` mode does not support channel rooms (not offered by the gateway).
  `onConnected()`, `onDisconnected()` and `onReconnecting()` follow the
  active transport
- `setupWithCustomServer(enableRealtimeGateway: false)` keeps MQTT even when
  the server asks for Phoenix; `QiscusSDK.realtimeMode` shows the mode in use
- fix `QError(QError(null))` when a request fails: `QError.from` now passes an
  existing `QError` through unchanged (used by `tryCatch`, `tryCR`, realtime
  sync and mqtt helpers), and `DioException`s are converted to a readable
  message: server `error.detailed_messages[0]` / `error.message` (falling
  back to HTTP status and body) when there is a response, and
  `<type>: <message/error>` (e.g. `connection error: SocketException: Failed
  host lookup ...`) when there is none, instead of `"null"`
- add optional `QError.statusCode` (HTTP status, null without a response);
  `message` and `stackTrace` are unchanged

# 2.3.1

- fix messages missed by realtime (MQTT) still never being fetched by sync
  when a later message arrived via MQTT: the sync cursor is global and
  forward-only, and every received message (including MQTT ones) advanced
  it, so a skipped id (e.g. 820) was never fetched once 825 arrived. The
  cursor now only moves from REST sync results; realtime messages no longer
  touch it. Messages re-fetched by sync that were already received via
  realtime are still deduplicated by id, so `onMessageReceived` does not
  fire twice

# 2.3.0

- fix messages missed by realtime never being fetched by sync: the global
  sync cursor was also advanced by `getChatRoomWithMessages`,
  `getNextMessagesById`, `getPreviousMessagesById` and `sendMessage`, so
  opening another room (or sending) skipped unreceived messages of other
  rooms. The cursor now only moves on sync results and received messages.
  Messages of an opened room can now also arrive via `onMessageReceived()`
  when realtime missed them; dedupe by id
- `synchronize()` without arguments now uses the current cursor, updates
  `currentUser.lastMessageId` too, and never moves the cursor backwards
- fix `onMessageDelivered()`/`onMessageRead()`/`onMessageDeleted()` dropping
  events for messages not sent in the current process: loaded and received
  messages are now tracked (bounded to the 2000 most recent), a late delivered
  receipt no longer downgrades a read message, and sync-event deletions no
  longer emit delivered receipts as deletions
- sync messages/events and reconnect realtime when the app returns to the
  foreground; add `handleAppResumed()` and
  `enableAutoSyncOnResume(enable:)` (on by default)
- delivered/read receipts now cascade: a receipt for message X in a room also
  raises every earlier own message in that room. One event is emitted per
  message whose status changed (oldest first); receipts that change nothing
  no longer fire
- `synchronizeEvent()` now emits its events on `onMessageDelivered()`,
  `onMessageRead()`, `onMessageDeleted()` and `onChatRoomCleared()` and moves
  the event cursor (forward only); without arguments it uses the current
  cursor
- `synchronize()`/`synchronizeEvent()` failures are reported only on
  `onRealtimeError()` instead of escaping as uncaught async errors
- fix `cancel()` on `onMessageDelivered()`/`onMessageRead()`/
  `onMessageDeleted()` subscriptions never completing; background sync
  polling now stops when the last listener cancels, and the status streams
  share one event-sync loop instead of competing over the event cursor
- fix delivered/read receipts and typing never arriving on brokers that reject
  wildcard room subscriptions (the production broker does):
  `subscribeChatRoom()` still subscribes the wildcard filters first, and when
  the broker rejects one (SUBACK failure) it falls back, for that topic kind
  only, to one `r/<room>/<room>/<userId>/r|d|t` topic per other participant,
  fetching the participants when the room has none.
  `addParticipants()`/`removeParticipants()` keep those topics in sync;
  participants added by others are picked up when the app calls
  `subscribeChatRoom()` again
- report local subscribe failures and broker SUBACK rejections through
  `onRealtimeError()` and `Debug.onMqttSubscribeFailed`, with non-room topics
  redacted; wildcard rejections handled by the fallback are not reported to
  `onRealtimeError()`. Disconnected or null subscribe results are no longer
  treated as success

# 2.2.7

- fix realtime delivery when the first application listener is attached after
  login/connection; initialize MQTT bridge callbacks before connecting, attach
  late listeners immediately, and release the bridge's source subscription when
  its last bridge consumer cancels or on disconnect, without polling or closing
  consumer streams on reconnect

# 2.2.6

- fix `onMessageReceived()` delivering messages duplicated or out of order,
  and messages reappearing after a sync cycle. The stream only dropped a
  duplicate when it directly followed the same id (`5,7,6,8,10,9,6` passed
  with `6` twice), and the `lastMessageId` cursor could move backwards when a
  message arrived late, so the next sync refetched almost the whole last batch
- messages are now delivered once per id, the cursor only moves forward, and
  each sync batch is delivered oldest first by `timestamp` (the server sends
  it newest first). Apps that relied on that newest-first batch order will now
  see it reversed
- document that `onMessageReceived()` does not guarantee order across the
  realtime and sync paths; apps should sort by `QMessage.timestamp`

# 2.2.5

- fix the `qiscus-sdk-version` request header reporting `flutter-2.2.1` since
  2.2.1; it is now generated from the package version, so it always matches
  the published release

# 2.2.4

- fix new messages not arriving in realtime while the user stays in a room.
  Two defects combined to cause it: the 1s connect timeout silently skipped
  every channel registration when the TLS handshake was slower than that, with
  no retry, so nothing was ever delivered over the realtime connection; and the
  REST sync fallback never ran because `isLogin` was read once before login and
  latched to `false` for the process lifetime. With both paths dead, messages
  only showed up on room re-entry
- harden the realtime listener so it is reattached on every reconnect path, and
  no longer close the app-facing message stream when the internal stream
  completes
- fix `synchronize()` resetting `lastMessageId` to 0 when the request failed,
  which made the next sync refetch history from the start
- enable keepalive on the realtime connection so a server that stopped
  responding is detected instead of leaving the client on an established but
  dead socket

# 2.2.3

- fix not firing events if there are multiple listeners

# 2.2.2

- fix not getting any new events after closing and opening realtime connection

# 2.2.1

- fix missing handler on message update for `failed` message status

# 2.2.0

- added message status `failed`

# 2.1.1

- bugfix using the wrong message type when generating message reply

# 2.1.0

- added support for message with reply type

# 2.0.12

- fix not saving latest message id when loading room and getting new message

# 2.0.11

- fix missed errors

# 2.0.10

- fix not sending `extras` data when creating room

# 2.0.9

- fix error or infinite loading when not connected to realtime server

# 2.0.8

- fix can not delete messages

# 2.0.7

- fix Bad Stream State on room cleared event

# 2.0.6

- fix throwing errors on certain method when not connection
  to realtime services

# 2.0.5

- change mqtt client id format
- fix opening & closing realtime connection manually

# 2.0.4

- remove wait on all method when not authenticated

# 2.0.3

- fix not sending user typing events

# 2.0.2

- fix could not send `clearMessagesByChatRoomId` and `deleteMessages`
- fix not saving synchronize `lastMessageId` and `lastEventId`
- implement sending `markAsDelivered` when receiving message
- implement `hashCode` and `toString` to some model

# 2.0.1

- fix unable to listen more than once on realtime events

# 2.0.0

- upgrade dependencies to use the stable version
- fix wrong message timestamp

# 2.0.0-beta.7

- implemented wether sync event should run or not based on app config

# 2.0.0-beta.6

- fix could not delete message

# 2.0.0-beta.5

- fix synchronize and synchronize event not running in background

# 2.0.0-beta.4

- fix not receiving incomming message

# 2.0.0-beta.3

- fix error when not connected to mqtt

# 2.0.0-beta.1

- introducing nullsafety
- removed all methods postfixed with `$`
- all methods now return Future or a Stream instead of using callback
  excluding `upload` and `sendFileMessage` as it is returing either
  an error, progress, and success result

# 1.0.18

- fix error on appconfig failing `setup` process
- fix not sending ajax request after updating to dio 4.0
- [internal] support for generating `AppConfig` from `Storage`
- updating some dependencies to the latest version and removing the least
  used dependencies
  - mqtt_client: ^6.0.0 -> ^9.4.2
  - dio: ^3.0.8 -> ^4.0.0
  - equatable: ^1.1.1 -> ^2.0.3
  - get_it: ^4.0.2 -> ^7.0.0
  - async: ^2.4.1 -> ^2.5.0
  - meta: removed

# 1.0.17

- Make `roomIds` parameter not required on `getFileList`
- Add include and exclude extension on `getFileList` method

# 1.0.14

- improve `setUser` method to allow for setting user
  even when realtime server aren't stable

# 1.0.13

- provide "FLUTTER_NOTIFICATION_CLICK" when getting push notifications from
  firebase

# 1.0.12

- fix not reconnecting to mqtt server after losing internet connection

# 1.0.11

- fix not connecting to mqtt when using `setUserWithIdentityToken` as authentication method

# 1.0.10

- fix not decoding emoji correctly when receiving message containing emoji

# 1.0.9

- add update message feature
- fix not getting mqtt event after calling `clearUser` and then `setUser`

# 1.0.8

- fix not calling callback on successful operation
- fix error when publishing mqtt event while mqtt still connecting
- fix not subscribing to message delete event
- fix still reconnecting when user already logged out

# 1.0.8-beta.2

- fix not calling callback on successful operation

# 1.0.8-beta.1

- fix error when publishing mqtt event while mqtt still connecting
- fix not subscribing to message delete event
- fix still reconnecting when user already logged out

# 1.0.7

- fix error when deleting message and clearing room
- fix not subscribing to mqtt event when it is still
  in connecting state
- fix sending empty json on some api request

# 1.0.7-beta.2

- fix keep on sending empty json

# 1.0.7-beta.1

- fix error when deleting message and clearing room
- fix not subscribing to mqtt event when it is still
  in connecting state

# 1.0.6

- fix can not connect to mqtt broker

# 1.0.5

- fix not stringified extras when creating room

# 1.0.4

- fix not parsing correct last event id
- fix missing implementation of room message cleared
- fix error while parsing `extras` and `payload`

# 1.0.3-dev.1

- trying to make this package compatible with dartjs

# 1.0.3-dev.1

- fix not using utc time when parsing timestamp
- another interval improvement

# 1.0.3

- Fix broken changes leftover

# 1.0.2

- Fix not sending the correct format of extras data for some API

# 1.0.2-dev.1

- fix not using utc time when parsing timestamp
- another interval improvement

# 1.0.1

- Nothing new
- No bugfix
- No improvement
- Just to make sure, the intended version are picked as latest by pub.dev

# 1.0.0

- Stable release
- fix not getting new message through sync service
  when mqtt are not connected
- fix error when getting room info
- fix error while listening to new message multiple times

## 1.0.0+beta5

- refactor some code
- other small improvement

## 1.0.0+beta4

- fix missing injected library (internal)
- fix missing `lastMessage` on `getRoomWithMessages` response
- QoL remove some unneeded method
- Improve some `toString` method for easier log reading
- Make a workaround for not subscribing to mqtt after successfully login

## 1.0.0+beta3

- fix not getting extras data for `QChatRoom`
- fix not using the right version number in ajax request headers

## 1.0.0+beta2

- fix cannot connect to broker server after
  getting new server from load balancer
- fix not stopping sync from running after logout / user
  are cleared
- fix error when clearing user
- migrating dart specific features into an extensions
- use a new object of Error instead of general Exception object
  for error generated by qiscus sdk

## 1.0.0+beta1

- Fix sdk not usable for multiple appId
- Fix not using appId as mqtt id
- Fix not making message as delivered when received
- Fix not able to send generated custom message

## 1.0.0+alpha6

- Fix cannot get user data
- Fix cannot determine if room are single, group, or channel
- Add more method which return Future

## 1.0.0+alpha5

- Fix not subscribing to new message

## 1.0.0+alpha4

- Fix not handling error on future `onError` handler

## 1.0.0+alpha3

- Add some method which will return a future instead of using callback
- Fix not using broker url from provided value
- Add generate message method helpers
- Fix last message always empty on room object
- Internal refactoring

## 1.0.0+alpha2

- Fix not sending the correct appId

## 1.0.0+alpha1

- Initial version
