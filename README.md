<p align="center"><img src="assets/icon.png" width="128" alt="OSLAvgangsBar icon"></p>

# OSLAvgangsBar

Live departure times for Oslo public transport in the macOS menu bar.

- Countdown to your next departure, updated every 30 seconds
- The next few departures, with live times, cancellations and disruption notices
- Any tram, bus, metro, train or ferry stop in Oslo
- Saved routes you can switch between, and an option to open at login

## Requirements

- macOS 15 Sequoia or later, on Apple silicon or Intel
- Xcode Command Line Tools (`xcode-select --install`)

## Install

Clone the repo and run `build.sh`. It builds the app, installs it in `/Applications` and starts it.

```
git clone https://github.com/benjaminkifle/OSLAvgangsBar.git
```

## Use

1. Click the menu bar item, then the gear, to open Settings.
2. Search for a stop and pick a line.
3. Click **Save route** to keep it.

To update, click **Update and restart** in Settings. Keep the cloned folder where it is, because the update builds from it. If an update fails, the details are in `~/Library/Logs/OSLAvgangsBar-update.log`.

## Data and license

Departure data comes from [Entur](https://developer.entur.no) under the [NLOD 2.0](https://data.norge.no/nlod/en/2.0) licence. The code is [MIT](LICENSE).
