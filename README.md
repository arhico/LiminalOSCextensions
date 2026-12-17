# LiminalOSC extensions

The extensions shipped with [LiminalOSC](https://github.com/arhico/LiminalOSC), an OSC remote control. This repository
is LiminalOSC's `extensions/` submodule and is built by its CMakeLists into `build/<config>/extensions/`:

```bash
git clone --recursive https://github.com/arhico/LiminalOSC.git      # or: git submodule update --init --recursive
```

| Extension | Kind | Does |
|---|---|---|
| [esp32cardtable](esp32cardtable/esp32cardtable.lua) | Lua script | ESP32 card table: the cards read by the [ESP32 card detector board](https://github.com/arhico/ESP32_CAM_CARD_DETECTOR) as OSC: zones, rows, piles, placed and removed cards; a row as a LiminalSequencer track's steps |
| [carddetect](carddetect/carddetect.cpp) | native (C++) | reads the cards on this computer, from any camera's JPEG snapshots |
| [example](example/example.c), [scriptexample](example/scriptexample.lua) | C, Lua | templates for new extensions |

Setting up the cards, what each sends and how to write one:
[LiminalOSC's README](https://github.com/arhico/LiminalOSC#cards-on-a-table).

## Card detector

Runs the detector of the [card detector board](https://github.com/arhico/ESP32_CAM_CARD_DETECTOR) (its `lib/`, the
`carddetect/External/CardDetector` submodule) on this computer: about 100 ms a frame instead of seconds on the board.

- **Camera picture**: a URL that answers with a JPEG, fetched again for every frame: the board's
  `http://cards.local/api/capture?size=uxga`, a phone's IP camera app, a webcam behind a snapshot server.
- **Decks folder**: where the board's trainer keeps its decks (`work`, a folder per deck holding `profile.json` and
  `model.cdm`; one deck's own folder gives the decks beside it; empty: the `work` of the CardDetector submodule this
  was built with). **Deck**: one of the decks found there (looked for again every few seconds, and the chosen one
  loaded again when trained again); None: only the picture is fetched, for drawing zones.
- **Lens angle**: the camera's diagonal field of view (66° for the board's OV2640); the camera may look at the table
  from the side, the tilt is worked out from cards lying alone and kept in the settings.
- **Send to**: `/ext/esp32cardtable` (the ESP32 card table, with **Cards from** set to Card detector). Each frame
  goes to `<Send to>/result` as the board's `/api/result` JSON, the picture to `<Send to>/picture` on the first frame
  and when `/ext/carddetect/picture` asks.

## Adding an extension

A folder per extension; list it in [CMakeLists.txt](CMakeLists.txt) with `losc_add_extension(<name>)` (C / C++ files,
a shared library) or `losc_add_script(<name>)` (Lua files). Libraries an extension needs go in its own folder,
submodules in `<name>/External/`. No JUCE in extensions: two copies of it in one process clash.

## Licence

AGPLv3 ([LICENSE](LICENSE)). The card detector's code and [cJSON](https://github.com/DaveGamble/cJSON) are used under
their MIT licences.
