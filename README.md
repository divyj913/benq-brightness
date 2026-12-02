# BenQ Brightness

A menu bar app that changes the brightness of a BenQ GW2786TC from a Mac. macOS won't do this for a non-Apple display, so the app sends the same command the monitor's own buttons use (DDC/CI). It is the real backlight, not a software dim.

It also works with other external monitors that accept DDC brightness, over USB-C or DisplayPort.

## Install

1. Download `BenQ-Brightness-macOS.zip` from [Releases](https://github.com/divyj913/benq-brightness/releases/latest).
2. Unzip it and move **BenQ Brightness** to your Applications folder.
3. Right-click the app and choose **Open**, then **Open** again. macOS blocks it the first time because it isn't notarized. After that it opens normally.

Apple Silicon only. macOS 14 or later.

If the slider does nothing, open the monitor's own menu and turn **System → DDC/CI** on. If Brightness Intelligence is on, the monitor may change the brightness back by itself.

## Use it

The icon is a sun and the current percent.

- Click it for the slider.
- Scroll on the icon to nudge it.
- Press ⌃⌥↑ and ⌃⌥↓ from anywhere.
- In the panel, **Allow brightness keys** makes the keyboard brightness keys control this monitor. macOS will ask for Accessibility access.
- **Open at login** is in the same panel. Right-click the icon to quit.

## Build it yourself

```bash
./build.sh
```

That compiles an app into `~/Applications/BenQ Brightness.app`.
