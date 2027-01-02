# Control4 drivers for Dyson robot vacuums

These drivers connect Dyson robot vacuums to a Control4 system through the MyDyson cloud, using the same account as the MyDyson app. Each robot gets a Navigator tile, keypad buttons with LEDs, programming events and commands, and on the 360 Vis Nav a "Clean <room>" button for every room on its saved map. A second tile opens a touchscreen page with status and controls.

> These drivers are unofficial. They are not made, endorsed or supported by Dyson or by Snap One / Control4. Dyson and the product names are trademarks of their owners. Dyson does not publish an API, and these drivers can stop working if Dyson changes its cloud or the robot firmware.

## Drivers in this repo

| Driver | File | Type | Version | Status | What it does |
|---|---|---|---|---|---|
| My Dyson Agent | `my_dyson_agent.c4z` | Agent | 2027.01.01.11 | beta | Signs in to the MyDyson account (email code), lists the robots, keeps one secure cloud connection per robot and sends commands |
| Dyson Vac Setup | `dyson_robot_vacuum.c4z` | UI Button (two tiles) | 2027.01.01.11 | beta | One per robot. Quick-tap tile (Dyson Vac Setup) and a panel tile (My Dyson) that opens a page with status, Start / Pause / Dock, modes and rooms; keypad links, room buttons, events, variables and programming commands |
| Dyson Vacuum Panel | `dyson_vacuum_panel.c4z` | UI Button (web view) | 2027.01.01.11 | beta | Older separate panel. Not needed from Dyson Vac Setup 2026.12.30.7, which has the panel built in |

Status is the release status the updater sees in `releases.json` (beta, release candidate or stable). `python3 tools/readme_status.py` checks this table against it, and `--fix` updates it.

## Features

- **Navigator tile:** state icon (docked, cleaning, paused, idle, fault, offline) and battery. A tap can be set to Clean/Pause, Clean/Dock or nothing.
- **Keypad links:** Clean/Pause (LED on while cleaning), Return to Dock (LED on when docked), Clean/Dock, Clean All Rooms (399), and one "Clean <room>" link per room (400 and up). LEDs flash on a fault.
- **Rooms (360 Vis Nav):** rooms come from the robot's most recently used saved map. Each room has a cleaning mode setting (App setting, Auto, Quick, Quiet, Boost). Pressing a room button again while that room is queued or cleaning sends the robot home.
- **Commands:** Start, Pause, Resume, Return to Dock, both toggles, Clean Room, Clean Rooms (list of names), Clean All Rooms (with a mode), Set Power Mode.
- **Power modes:** Auto / Quick / Quiet / Boost on the 360 Vis Nav, Quiet / High / Max on the 360 Heurist, Quiet / Max on the 360 Eye.
- **Events:** Cleaning Started, Paused, Resumed, Finished, Stopped; Needs Charge; Docked; Fault and Fault Cleared; Battery Low; Went Offline and Came Online; Command Failed.
- **Variables:** STATE, STATE_TEXT, BATTERY_LEVEL, IS_CLEANING, IS_PAUSED, IS_DOCKED, IS_ONLINE, HAS_FAULT, POWER_MODE.
- **Live updates:** status is pushed from Dyson's cloud (MQTT over a secure WebSocket). There is no polling.
- **Debug Mode:** off by default, and turns itself off after 10 minutes.
- **Updates from this repo**, and reports to the THEORY Driver Hub when it is installed (see below).

## Cloud API reference

[docs/API.md](docs/API.md) lists every Dyson cloud address and live-link message these drivers use or know of, what each returns, and which were confirmed on a real robot.

## Graphics

### Icons

![Composer and Navigator icons used by these drivers](docs/icons.png)

Built from the published `.c4z` files with `python3 tools/icon_sheet.py`. Run it again after changing any icon.

### Robot pictures

The **Robot Picture** property on Dyson Vac Setup chooses the picture on the My Dyson page and both tiles. **Match Model** (default) uses a drawing of the model the cloud reports; **Generic** uses the round robot. Models without a drawing yet use the generic robot. Drawn so far: 360 Vis Nav (roller at the top, as the MyDyson app shows it).

To add a model: draw `icons/<key>_<state>_<70|90|300>.png` for the eight states (docked, charging, cleaning, returning, paused, idle, fault, offline), add those states to both `navigator_display_option` blocks in `driver.xml`, add the cloud product type to `MODEL_ART` in `driver.lua`, and add its page drawing to `index.html`.

![My Dyson page with the 360 Vis Nav picture](docs/my-dyson-page-visnav.png)

### Room tiles

![Room tiles with room icons, dust predictions and last cleaned](docs/my-dyson-rooms.png)

On the Rooms tab each room shows a room-type icon, Dyson's dust prediction for it (a coloured ring and "Moderate", "Moderate high" or "High dust") and when it was last cleaned. Dust levels are bands of the milligrams Dyson predicts: under 20 Low, under 200 Moderate, under 500 Moderate high, otherwise High. Last cleaned comes from Dyson's cleaning history, and the driver also records it when the robot finishes a room. Names are examples.

### My Dyson page

![My Dyson page: choosing rooms while docked, and cleaning with the status banner and timer](docs/my-dyson-page.png)

The page that opens from the My Dyson tile (Dyson Vac Setup 2026.12.30.17). Left: two rooms picked for a clean while docked. Right: a clean in progress, with the status banner shown after a press, the room the robot is in, and the cleaning timer. Robot and room names are examples.

## Tested equipment

Only what was confirmed on real hardware is listed here.

| Model | Type | Firmware | Driver version | Verified | Notes |
|---|---|---|---|---|---|
| Dyson 360 Vis Nav (RB03) | Robot vacuum | RB03PR.01.08.006.5079 | 2026.12.30.1 | Sign-in with the emailed code, robot found on the account, secure cloud connection, live state and battery, rooms loaded from the saved map. On Dyson Vac Setup 2026.12.30.12: the My Dyson page tile shows live state in the Control4 app for Android and is listed under Comfort in its room by itself. Updates through this repo confirmed. From the My Dyson page: whole-home Start (Dyson Vac Setup 2026.12.30.12), a one-room clean and Dock (agent 2026.12.30.4, Dyson Vac Setup 2026.12.30.15). Room tiles with room icons, Dyson dust predictions and last cleaned from the cleaning history (agent 2027.01.01.4, Dyson Vac Setup 2027.01.01.7). Model picture and state icons on both tiles (Dyson Vac Setup 2026.12.31.1) | Pause and resume not confirmed yet; room cleans only confirmed from the page (see below) |

Control4 OS tested: 4.3.0

## Untested or partly tested

These follow the same cloud protocol but have not been confirmed on a robot yet. Reports are welcome.

| Model / feature | Status | Notes |
|---|---|---|
| Pause, Resume | Untested | Commands `PAUSE`, `RESUME`. Start and Return to Dock are confirmed |
| Room cleaning from room buttons and Clean Room commands | Partly tested | A one-room clean from the My Dyson page is confirmed; keypad room buttons and programming commands use the same path but were not tried |
| Dyson 360 Heurist | Untested | Topic type `276` |
| Dyson 360 Eye | Untested | Topic type `N223` |
| Per-room cleaning mode | Untested | The mode is a saved per-room setting in Dyson's cloud. The agent changes it just before a room clean starts, so the MyDyson app shows the same mode afterwards. If that call fails, the clean still starts with the app's setting and Command Failed fires |
| Panel page on Control4 touchscreens | Untested | Confirmed in the Control4 app for Android (state arrives through the PANEL_STATE variable). If the page stays on "Connecting…", tap its header four times to open its console |
| China region accounts | Untested | Cloud Region = China |

## Known limitations

- Newer Dyson robots (Spot+Scrub Ai, Nurovi) use a different message format and are not supported.
- Maps, camera images and cleaning history stay in the MyDyson app.
- Up to 8 robots per agent and 16 rooms per robot.
- Dyson's cloud is undocumented and can change without notice.

## Requirements

- Control4 OS 3.3.0 or later
- A MyDyson account with email and password sign-in, with the robot already set up in the MyDyson app
- Internet access from the controller (HTTPS and secure WebSocket on port 443, including `*.iot.*.amazonaws.com`)

## Installation

1. Download the `.c4z` files from the newest folder in [`c4z/`](c4z/).
2. In Composer Pro, add **My Dyson Agent** under Agents.
3. Set **Cloud Region**, **Email** and **Password**, then run **Send Verification Code**. Type the emailed code into **Verification Code**. Check **Account Status**, **Robots Found** and **Cloud Connections**.
4. Add one **Dyson Vac Setup** driver per robot to a room and pick the robot in **Dyson Robot**.
5. To show it in Navigator, make the driver Visible in the room's Navigator settings (for example under Comfort), then refresh Navigators.
6. The panel page tile, **My Dyson**, is made Visible under Comfort in the driver's room the first time the driver starts. Refresh Navigators to see it. After that it stays as you set it in Composer.

## Updates

All three drivers check this repo's `releases.json`. **Current Version** shows what is installed and **Server Version** the newest stable release. **Available Versions** lists every newer release, beta included; pick one and run **Install Selected Version**, or run **Update to Latest Stable**. **Automatic Updates** is off by default. When on, it installs stable releases once they have been stable for **Stable Days**, between 2 and 5 AM. Downloads are checked against their SHA-256 first.

Versions are dates: `YYYY.MM.DD.N` (build date and build number that day). Release status (beta, stable and so on) is kept separately in `releases.json`.

## Driver Hub

If the THEORY Driver Hub agent ([control4-driver-hub](https://github.com/theoryav/control4-driver-hub)) is installed, the drivers report to it while its server is on: log lines, state, and read-only reports (agent: **Status Report**, **Robot State**; vacuum: **Vacuum Report**; panel: **Panel Report**, **Panel State**). Passwords and tokens are never included, and serial numbers are shortened to their last four characters.

## Adding a new robot or feature

- **Agent** (`src/agent/driver.lua`): sign-in (`StartSignIn`, `VerifyCode`), robot list (`LoadDevices`), rooms (`LoadZones`), the cloud connection (`Connect`, WebSocket and MQTT functions), and commands (`RobotCommand`, `CleanRooms`). Supported robot types are in `MODELS`. `SendStatus` turns a robot's status into the message sent to its vacuum driver.
- **Vacuum driver** (`src/vacuum/driver.lua`): states in `StateText` and `Flags`, power modes in `POWER_LISTS` and `POWER_TEXT`, room buttons from `ROOM_BINDING_BASE`.
- **Panel** (`src/panel/www/index.html` and `driver.lua`): the page and its relay to the vacuum driver.

To report a model or a problem:

1. Install the drivers and turn on Debug Mode on the agent.
2. Run **Robot State** through the Driver Hub, or send the Lua output. It shows the robot's last status fields with the serial shortened.
3. Open an issue with the robot model, what works, what doesn't, and that report.
4. Or add the model to `MODELS` (and its power modes), run the tests, and open a pull request.

## Reporting problems

Open an issue with: driver versions, Control4 OS version, robot model, what you expected, what happened, and the Lua output with Debug Mode on (or the Driver Hub reports). Remove anything personal, such as email addresses and serial numbers, before posting.

## Repository layout

| Path | What |
|---|---|
| `c4z/<version>/` | Built drivers for each release |
| `releases.json` | Release list read by the updater (status, stable date, file URLs, SHA-256) |
| `src/agent/`, `src/vacuum/`, `src/panel/` | Driver source, with the `hub_reporter.lua` and `theory_updater.lua` add-ons |
| `src/test_harness.lua` | Simulated controller that loads all three drivers (Lua 5.1 + lua-cjson) |
| `tools/releases.py` | Adds releases to `releases.json` and changes their status |

## Building from source

```
cd src/agent  && zip -X -r ../../my_dyson_agent.c4z .
cd ../vacuum  && zip -X -r ../../dyson_robot_vacuum.c4z .
cd ../panel   && zip -X -r ../../dyson_vacuum_panel.c4z .
```

Set `DRIVER_VERSION` in driver.lua and `<version>` in driver.xml (`YYYYMMDDNN`) for every build.

Tests: `lua5.1 src/test_harness.lua src`

Documentation: each driver's Documentation tab (`src/<driver>/www/documentation.html`) is made by `python3 tools/docgen.py` from `src/<driver>/doc.yaml`, driver.xml and driver.lua. Edit doc.yaml, not the HTML. Run `python3 tools/docgen.py --check` before every build: it fails if any property, action, command, event, variable or connection is not documented, or if the version history doesn't match the driver's version.

## Licence

Copyright (c) 2026-2027 Steven Stogrin and THEORY. Released under the MIT licence, see [LICENSE](LICENSE): anyone may use, change, share or sell this code, as long as the copyright and licence notice stay with it. It comes with no warranty.
