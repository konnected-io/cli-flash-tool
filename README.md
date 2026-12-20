# Konnected cli-flash-tool

This is the tool we use to flash and pre-flight devices after manufacturing. It's a terminal console
written in Ruby that downloads firmware, flashes each board, optionally self-tests it, pre-registers it in
Konnected Cloud, and prints its label, several boards at a time.

## Prerequisites

This tool was written and tested on a Mac, but should work on Linux just as well. It may need some modification to run
on Windows.

### Ruby

Requires the [ruby version specified](.ruby-version). Recommended to use [rbenv](https://github.com/rbenv/rbenv) to 
manage Ruby versions.

```zsh
brew install rbenv ruby-build       # Mac
# or
sudo apt install rbenv              # Debian/Ubuntu

rbenv init
rbenv install 3.2.2
```

### esptool
Requires [esptool](https://github.com/espressif/esptool) to flash and communicate with the ESP.

```shell
brew install esptool                # Mac
pip install esptool                 # any system with Python
```

### ~/Downloads directory
The program will download firmware images to `~/Downloads`. Make sure this directory exists!

## Installation

Steps to install and set up this program. 

### Clone or download this repo:
Open a terminal window and navigate to your preferred workspace directory, then run:
```shell
git clone https://github.com/konnected-io/cli-flash-tool.git 
```

Or, download the ZIP of this repo from Github.

### Bundle
Installs all Ruby dependencies
```shell
cd cli-flash-tool
bundle
```

### Setup `config.yaml`
Copy the `config.yaml.example` file in the root of this repo to `config.yaml`:
```shell
cp config.yaml.example config.yaml
```

Now edit the `config.yaml` with your settings and preferences. Here's an example:
```yaml
flash: true
network_check: true
preregister: true
bays: 4
sound: false
label_printer:
  enabled: true
  type: pdf
  name: Brother_QL_810W
  ip: 192.168.1.33
serial_port_pattern: /dev/cu.usbserial*
```

#### flash
Set to `true` to flash the firmware, otherwise firmware will not be modified.

#### network_check
Set to `true` to run the Alarm Panel Pro network check.

#### preregister
Set to `true` to register each board in Konnected Cloud (signs in with AWS SSO).

#### bays
How many bays the dashboard shows (default 4). More appear if more boards are plugged in, up to 9.

#### sound
Set to `true` for sound cues (macOS): a board is ready, a board failed, a board needs you. Can also be
switched on the main menu.

#### label_printer
* *enabled* - `true` to enable label printing
* *type* - `zpl` if using a Zebra printer, otherwise `pdf`
* *name* - The CUPS name of the printer (use `lpstat -a`)
* *ip* - The IP address of the printer (only needed when using Zebra printers)

#### serial_port_pattern
A file path pattern to scan for devices connected via USB/UART ports.

#### self_test
Settings for self-test mode (see [Self-test](#self-test-gdo-blaq--gdo-white) below):
* *wifi_ssid* / *min_rssi* - optional: require this SSID in the device's WiFi scan at this strength
* *report_timeout* - seconds to wait for the device's report (default 240)
* *GDOv2-Q* / *GDOv2-S* - per-model sections, each with:
  * *sheet_id* / *sheet_tab* - Google Sheet that results are appended to. Each model has its own
    columns, so give each its own sheet or tab; the tool won't write under another model's header.
  * *firmware* - optional local self-test `.bin`, instead of the one attached to the latest
    release. It must be that model's self-test build (checked before flashing).

  A model section can also override any of the shared settings. Flat `sheet_id` / `sheet_tab` /
  `firmware` keys outside a section are the original blaQ-only form and still apply to the blaQ.

## Running
Run the program by executing it in Ruby:
```shell
bundle exec ruby cli_flash_tool.rb
```

The console opens on the main menu, after checking the station (esptool, the cloud sign-in, the label
printer). Press a product's key to start a run: `1`-`6` to flash and prep, `W` / `Q` to self-test and flash
returned garage door openers. The firmware is downloaded, then the dashboard comes up. Plug boards into the
USB hub and each one starts on its own.

Also on the menu: `B` batch number (this month's YYMM unless you change it), `G` a goal for the run (the
dashboard then shows progress and time to go), `S` sound cues, `C` re-run the station checks, `X` exit.

### The dashboard

Each board gets a bay: a card with its device ID, the steps it goes through (FLASH, NETWORK, CLOUD,
LABEL...) and what it is doing right now. Green **READY** means unplug it and load the next one; red
**FAIL** says why. An amber card needs you: connect ethernet, apply the harness, or answer a question.

| Key | |
|---|---|
| `Y` / `N` | answer the question on a bay (self-test: was the light/sound pattern right?) |
| `R` | retry a failed board without unplugging it |
| `1`-`9` | pick a bay first, when more than one is waiting for `Y` / `N` or `R` |
| `ESC` | back to the menu (asks first if boards are still in progress) |

A hub port that keeps its name normally gets the same bay back, so the bays line up with the bench.

`CTRL-C` at the menu exits. Boards being flashed are not interrupted by `CTRL-C` until you confirm.

### Demo mode

```shell
bundle exec ruby cli_flash_tool.rb --demo
```

Simulated boards plug themselves in and go through the whole process, including a few failures. Nothing
is downloaded, flashed, registered, written to the results sheet or printed. Use it to learn the keys or
to work on the console (`lib/console/`); `DEMO_FAST=1` shortens the waits and `DEMO_SCRIPT=ok,flash,test`
sets what happens to each board in turn (see `lib/console/demo.rb`).

## Self-test (GDO blaQ / GDO White)

For returned units (or any unit you want checked before it ships), pick **Garage Door Opener White
(v2-S)** (`W`) or **Garage Door Opener blaQ** (`Q`) under **SELF-TEST + FLASH** on the main menu. For
each unit the tool:

1. Erases the chip and writes the self-test firmware (`konnected-esphome-selftest-GDOv2-Q-*.bin`
   or `-GDOv2-S-*.bin` from the latest konnected-esphome release, or that model's
   `self_test.<model>.firmware`).
2. Waits for its report over USB. The unit plays a rising tone each time it wants the next part
   of the fixture (the bay shows **APPLY HARNESS**). If contact slips it plays a two-note tone
   and retries, up to 3 times.
3. Asks the operator to confirm the light/sound pattern — blue LED, white LEDs, a beep. Press
   **y** or **n** (with several units waiting, press the bay number first).
4. **Pass:** writes the stock firmware, pre-registers the device in Konnected Cloud (resetting
   a returned unit's record as new), and prints the normal label.
   **Fail:** appends a row to the results sheet and prints a failure label with the reason and
   the sheet row number, to stick on the unit for repair.

Every unit, pass or fail, gets a sheet row, and a copy goes to `self-test-results.jsonl`.

### Test harness: GDO blaQ

No garage door opener is needed. The harness is:
* 12V into the barrel jack
* a **2.2kΩ** resistor from that same 12V to the blaQ's Security+ data terminal (the one wired to
  the opener's red terminal), and the 12V ground to the blaQ's ground terminal (white)

It can be screwed in or just held against the terminals.

### Test harness: GDO White

Power and USB as usual, plus two things the operator applies when the unit beeps:
* **Range box** — a box the unit sits under, so its range sensor reads about **140mm** to the top.
  First rising tone: put the unit under the box. A short "got it" chirp when the reading is steady.
* **Terminal block** — pressed onto the terminals by hand. Second rising tone: press it on.

  ```
  DOOR (one side)   ------------- IN
  DOOR (other side) ------------- GND (the INPUT's ground)
  STR-  ------------------------- IN
  STR+  (not connected)
  ```

  The relay and the STR output each pull IN to ground when on; the unit switches them one at a
  time (never both) and checks IN follows. The relay comes on first and stays on until the
  block lands.

### Google Sheet access

Results are written with a Google service account. Set `GOOGLE_APPLICATION_CREDENTIALS` in `.env`
to the account's JSON key file, and share the sheet with the account's email as an **Editor**.

### Failure reasons

| Label | Meaning |
|---|---|
| **GDO blaQ** | |
| `NO CONTACT/0V` | the harness never made contact in 45s — or the bus is shorted / TX stuck on |
| `BUS AT 0V` | the line read 0V during the test |
| `BUS ECHO 1200` / `BUS ECHO 9600` | bytes sent on TX didn't come back on RX (Security+ 1.0 / 2.0 format) |
| **GDO White** | |
| `RANGE NO I2C` | the range sensor didn't answer on I2C |
| `RANGE SENSOR` | no steady reading at the box height (box not placed, or sensor / lens fault) |
| `NO CONTACT` | the terminal block never made contact in 45s — or IN, the relay and STR are all dead |
| `RELAY DEAD` / `RELAY STUCK` | the relay didn't close / didn't release (or the input is shorted) |
| `STR DEAD` / `STR STUCK ON` | the STR output didn't switch on / off |
| **Both** | |
| `WIFI RF` | no access points, or `wifi_ssid` missing / weaker than `min_rssi` |
| `LED/BUZZER` | operator rejected the light/sound pattern |
| `TEST FW MISMATCH` | the self-test firmware's report format or model isn't what this tool expects |
| `NO TEST REPORT` | the self-test firmware never reported (didn't boot?) |
| `FLASH FAIL` | esptool couldn't write the self-test or stock firmware |

A check that failed only part of the time says `intermittent` in the sheet details — usually the
harness slipping rather than the unit.

`+N` after a reason means N more checks also failed; the sheet row has the details.
