# FHEM ImmichKiosk

FHEM module to control an [immich-kiosk](https://github.com/damongolding/immich-kiosk) slideshow:
album selection, virtual albums, automatic album rotation and offline mode via URL parameters. Optional: push the
URL to a Fully Kiosk Browser via its REST API.

No SSH, no scripts on the kiosk host, no changes to `config.yaml`.

> ℹ️ The module is developed with ✴️ LLM assistance.
> It is tested in the maintainer's own setup, both on a hardware photo frame with Fully integration and in various browsers;
> ⚠️ use at your own risk.

## Requirements

- Immich API key with permissions `album.read` and `asset.read` (the latter only for layout calculation)
- immich-kiosk reachable from the display device
- optional: Fully Kiosk Browser with Remote Admin enabled

## Installation

```
update add https://raw.githubusercontent.com/binford6000/fhem-immichkiosk/main/controls_immichkiosk.txt
update
shutdown restart
```

## Quick start

```
define kiosk ImmichKiosk http://immich.lan:2283 http://kiosk.lan:3000
set kiosk apiKey <immich-api-key>
attr kiosk fullyUrl http://10.3.3.50:2323
set kiosk fullyPassword <fully-password>
set kiosk album <name>
set kiosk rotation on
```

Full documentation: `help ImmichKiosk` in FHEM.

Support and discussion: [FHEM Forum (Multimedia)](https://forum.fhem.de/index.php?topic=145917.0)
