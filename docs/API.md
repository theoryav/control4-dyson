# Dyson cloud: communication endpoints

Reference for the My Dyson Agent and Dyson Vac Setup drivers. It covers every endpoint we know of, whether the drivers use it or not, and what each one returned. Field names only: no real values, serials, IDs or room names.

Last updated 2027-01-01. "Confirmed" means seen working with a real 360 Vis Nav (RB03) on a Control4 CORE 3, OS 4.3.0. "Known" means documented publicly but not yet tried. Dyson does not publish this API; it can change without notice.

## Transport

| Item | Value |
|---|---|
| REST base (global) | `https://appapi.cp.dyson.com` |
| REST base (China) | `https://appapi.cp.dyson.cn` |
| REST headers | `User-Agent: android client`, `Accept` and `Content-Type: application/json`, `Authorization: Bearer <token>` after sign-in |
| Live link | MQTT 3.1.1 over secure WebSocket (`GET /mqtt`, subprotocol `mqtt`, port 443) to the AWS IoT endpoint returned by iot-credentials |
| Live link auth | Headers from iot-credentials: `<TokenKey>: <TokenValue>`, `X-Amz-CustomAuthorizer-Name`, `X-Amz-CustomAuthorizer-Signature` |

## REST endpoints

| Method and path | Status | Used by driver | What it returns / does |
|---|---|---|---|
| `GET /v1/provisioningservice/application/Android/version` | Confirmed | Yes, before sign-in | App version check. The body isn't used. |
| `POST /v3/userregistration/email/userstatus` | Confirmed | Yes | Body `{email}`. Returns `accountStatus` (ACTIVE expected). |
| `POST /v3/userregistration/email/auth` | Confirmed | Yes | Body `{email}`. Emails a one-time code and returns `challengeId`. HTTP 429 when asked too often. |
| `POST /v3/userregistration/email/verify` | Confirmed | Yes | Body `{challengeId, email, otpCode, password}`. Returns `token` (bearer). |
| `GET /v3/manifest` | Confirmed | Yes | List of devices: `serialNumber`, `name`, `productName`, `type`, `connectedConfiguration.mqtt.mqttRootTopicLevel` (robot type: 277 Vis Nav, 276 Heurist, N223 Eye), plus firmware details. |
| `POST /v2/authorize/iot-credentials` | Confirmed | Yes | Body `{Serial}`. Returns `Endpoint` and `IoTCredentials` {`ClientId`, `TokenKey`, `TokenValue`, `TokenSignature`, `CustomAuthorizerName`}. |
| `GET /v1/app/{serial}/persistent-map-metadata` | Confirmed | Yes (room list, modes) | A list of saved maps, each with `id`, `name`, `lastVisited`, `zonesDefinitionLastUpdatedDate`, `zones[]` {`id`, `name`, `icon` (e.g. bathroom, dining_room, kitchen, living_room), `area` (m²)}, and `zoneProperties[]` {`zones[]`, `zoneBehaviours` {`cleaningStrategy`, `vacuumPowerMode`}}. No dust or last-cleaned data. |
| `PUT /v1/app/{serial}/{mapId}/zones/{zoneId}/zone-behaviours` | Confirmed address | Yes (room mode before a room clean) | Body `{cleaningStrategy}`. Saves the room's cleaning mode in the cloud, and the MyDyson app shows it. The older path `.../persistent-maps/{mapId}/zones/{zoneId}/behaviour` doesn't work. |
| `GET /v1/app/{serial}/recommended-cleans` | Confirmed | Yes, from agent 2027.01.01.3 (after each clean and hourly) | List per map: `persistentMapId`, `zonePredictions[]` {`zoneId`, `zoneDustMilligrams[]` {`name` (extraFine, fine, medium, large, other, total), `weight` (mg)}}. A zone can have an empty list. This is the MyDyson app's per-room "dust prediction". The drivers use `total` and band it: under 20 mg Low, under 200 Moderate, under 500 Moderate high, otherwise High (our own bands, roughly matching the app). |
| `GET /v1/{serial}/clean-maps` | Confirmed | Yes, from agent 2027.01.01.4 (last cleaned per room, at start-up and after each clean) | Cleaning history, newest first. Each clean: `cleanId`, `sequenceNumber`, `persistentMap` {`id`, `cleanMapPosition`}, `zoneStatus[]` {`zoneId`, `cleanStatus` (e.g. CLEAN_COMPLETE); can be null}, `cleanTimeline[]` {`eventName` (RUN_STARTED/ENDED, CLEAN_STARTED/ENDED, TRAVERSE_STARTED/ENDED, ZONE_ENTERED/LEFT, PERSISTENT_MAP_CHANGED), `time` (ISO UTC), `zone`, `targetZone`, `persistentMapId`, `reason`, `faultCode`, `faultType`, `faultLocation`}, `robotPath[]`, `zones` {`resolution`, `data`}, `cleanedFootprint` and `occupancyProbability` {`resolution`, `data` (base64 PNG)}, `lowSensitivityObjects`, `highSensitivityAdditionalObjects`. Large (pictures). The drivers take each zone's newest CLEAN_COMPLETE and that clean's CLEAN_ENDED time. |
| `GET /v1/app/{serial}/persistent-maps/{mapId}` | Confirmed (partly read) | No (Cloud Lookup only) | Full saved map: `id`, `version`, `offset` {`x`, `y`, `angle`}, `visitedFootprint` {`resolution`, `data` (base64 PNG)}, more fields to be recorded. |
| `GET /v1/mapvisualizer/devices/{serial}/map/{mapId}` | Known | No | Map picture (PNG or JPEG). |

## MQTT (live link)

Topics: subscribe `{type}/{serial}/status`, publish `{type}/{serial}/command`. Payloads are JSON with `msg` and `time` (ISO UTC).

### Commands sent (topic `command`)

| msg | Status | Body |
|---|---|---|
| `REQUEST-CURRENT-STATE` | Confirmed | `{}`. The robot answers with CURRENT-STATE. |
| `START` (whole home) | Confirmed | `mode-reason: RAPP`, `fullCleanType: immediate`. Optional power: `cleaningStrategy` (Vis Nav) or `fullCleanPowerMode`. |
| `START` (rooms) | Confirmed | `mode-reason: LAPP`, `fullCleanType: immediate`, `cleaningMode: zoneConfigured`, `cleaningProgramme` {`persistentMapId`, `orderedZones: []` (must be an array), `unorderedZones: [zoneIds]`, `zonesDefinitionLastUpdatedDate` (required, otherwise it becomes a whole-home clean)}. The earlier form with RAPP and no orderedZones was ignored. |
| `ABORT` | Confirmed | `mode-reason: RAPP`. Ends the clean and the robot goes back to the dock. |
| `PAUSE`, `RESUME` | Untested | `mode-reason: RAPP`. |
| `STATE-SET` | Untested on Vis Nav | `defaults` {`defaultCleaningStrategy`} or `data` {`defaultVacuumPowerMode`}. |

### Messages received (topic `status`)

`CURRENT-STATE` (full) and `STATE-CHANGE` (carries `oldstate`/`newstate` and `old`/`new` variants of the fields below). Fields seen on the Vis Nav:

| Field | Meaning |
|---|---|
| `state` | For example INACTIVE_CHARGED, INACTIVE_CHARGING, FULL_CLEAN_INITIATED, FULL_CLEAN_DISCOVERING, FULL_CLEAN_RUNNING, FULL_CLEAN_TRAVERSING, FULL_CLEAN_PAUSED, FULL_CLEAN_ABORTED, FULL_CLEAN_FINISHED, FULL_CLEAN_CHARGING, FULL_CLEAN_NEEDS_CHARGE, FAULT_* |
| `batteryChargeLevel` | Percent |
| `cleanDuration` | Seconds of cleaning so far. Cleared when the clean ends. |
| `cleanId`, `sessionId` | IDs of the current clean |
| `currentCleaningMode` / `defaultCleaningMode` | `global` (whole home) or `zoneConfigured` (rooms) |
| `currentCleaningStrategy` / `defaultCleaningStrategy` | auto, quick, quiet, boost |
| `currentVacuumPowerMode` | Number |
| `fullCleanType` | `immediate` during a started clean |
| `cleaningProgramme` | Echo of the room START programme |
| `zoneStatus[]` | One entry per zone, in map zone order, each with `cleanStatus` (CLEAN_NOT_REQUESTED, CLEAN_IN_PROGRESS, others to be recorded) |
| `zoneId`, `newZoneId`, `oldZoneId`, `traverseTargetId` | The zone the robot is in, or heading to |
| `globalPosition` | [x, y] position on the map |
| `persistentMapId`, `zonesDefinitionVersion` | Map in use |
| `activeFaults[]` | Fault list, each with `faultCode` |
| `endOfClean` | true after a clean ends |
| `channel`, `rssi` | Wi-Fi channel and signal |
| `outOfBoxState` (and `new`/`old`) | Setup state, OUT_OF_BOX_COMPLETE |

Not seen in a 6-minute room clean: any time estimate, remaining time, progress or area cleaned.
