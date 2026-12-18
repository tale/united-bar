# United Bar

A macOS menu bar app to track your United Airlines flight in real-time using
the free in-flight Wi-Fi while in the air. No internet connection required!

```
✈ LAX → IAD 2h 20m
```

Clicking it opens the panel:

![The United Bar panel, tracking UA 1962 from LAX to IAD](docs/screenshot.png)

## Install

```sh
brew install --cask tale/tap/united-bar
```

Requires Apple Silicon, macOS 14+.

## How it works

When you connect to in-flight Wi-Fi, you're able to go to `unitedwifi.com` and
view live flight information. The data runs on a machine in the plane which we
poll once a minute, and every few seconds once you're within 15 minutes of
landing and the countdown starts moving:

```
https://www.unitedwifi.com/api/flight/portal/v1/flifo
```

From there it's as simple as parsing some JSON and rendering it nicely!

Planes with Starlink Wi-Fi use `onboard.united.com` instead. Both are
supported, but Starlink has the most detail, like baggage claim and
destination weather.

