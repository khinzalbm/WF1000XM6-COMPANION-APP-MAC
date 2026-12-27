# Codecast

A menu bar app that sends your Mac's sound to Bluetooth headphones with LDAC,
using the Mac's built-in Bluetooth. No driver, no kernel extension, no administrator password.

## Install

Needs an Apple silicon Mac with macOS 15 or later.

1. Download `Codecast.zip` from this page's Releases, open it and move Codecast to Applications.
2. Open it. macOS blocks it the first time, because the app is not notarized by Apple: go to System
   Settings › Privacy & Security, scroll down and click Open Anyway.
3. Allow Bluetooth and system audio recording when asked.

## Build

    make

needs only Apple's Command Line Tools and creates `build/Codecast.app`. `make test` runs the
offline checks. GitHub builds the app on every push; pushing a tag such as `v0.1` publishes a release.

## How it works

1. macOS connects the headphones as usual. A helper process then makes it let go of the audio and
   opens the audio control channel (AVDTP) on the same connection, in about a second.
2. Codecast agrees on the LDAC settings with the headphones and opens the media channel.
3. A Core Audio process tap records what the Mac plays and mutes the Mac's own speakers meanwhile.
4. The sound is encoded and sent; the bitrate follows the quality of the link.
5. On Disconnect the headphones are handed back to macOS.

The Mac's volume keys keep working. If the headphones drop out, the Mac's output is muted so that
the music does not jump to the speakers; unmute it with the volume keys.

## Headphone settings

The panel shows the battery and switches noise control over the headphones' own settings channel
(Bluetooth RFCOMM): Noise Canceling, Ambient Sound and Off on Sony; Quiet, Aware, Immersion and
Cinema on Bose. Headphones usually accept one such client at a time, so while Codecast is streaming,
or its panel is open, the phone app of the headphones may not connect.

## Limits

- It uses private macOS Bluetooth interfaces, so a macOS update can break it.
- The headphones' microphone is not available while streaming. Disconnect before a call.
- Video is not delay-compensated: players see the speakers, not the headphones.
- The app is not signed with an Apple developer certificate. macOS recognizes it by its identifier alone,
  so its permissions survive updates, but another app using the same identifier would get them too.
- The headphones must support LDAC. Others can still show their battery and noise control if they are Sony or Bose.

## Credits

- libldac, Sony, Apache License 2.0
- Bluetooth channel handling follows Fidelis (MIT); taking over from macOS and
  socket pacing follow Blue Bloom (MIT)
- Headphone settings follow the message formats documented by xmctl (Sony, MIT, building on
  SonyHeadphonesClient) and bosectl (Bose, MIT)

Licence texts are in `Licenses/`. LDAC is a trademark of Sony.
