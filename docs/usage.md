# setup + controls

## run it

[download the dmg](https://github.com/callbacked/kinesis/releases/latest) and drag kinesis into applications. needs macos 14+ and bluetooth.

to build from source, install xcode with a swift 6 toolchain:

```sh
./scripts/build.sh
open dist/Kinesis.app
```

the build produces a universal app for apple silicon and intel. the app is native swift, including bluetooth, packet decoding, and the dial. no python worker or environment to keep running.

the script uses your apple development signing identity if exactly one is available. you can choose one with `KINESIS_SIGNING_IDENTITY`. without one, it uses ad hoc signing, which can make macos ask for accessibility access again after a rebuild. quit kinesis before rebuilding.

## connect

1. [factory reset](https://www.meta.com/help/ai-glasses/1481163499576351/) your band first (hold its button for about 16 seconds), so it starts fresh.
2. put your band in pairing mode (hold its button for 3 seconds until it flashes) and click **pair band**. kinesis finds it, signs you in with meta once, and claims it for this mac. it remembers the band afterward.
3. allow bluetooth when macos asks, and accept the bluetooth pairing request. grant kinesis accessibility access to send shortcuts.
4. click **enable controls** and try a gesture.

closing the window keeps the connection in the menu bar. pause controls there whenever you want. quitting disconnects the band. the battery reading refreshes while connected. the column on the left is your band: its state, battery, and one button that always offers the next step, from **pair band** to **connect** to **enable controls**.

the meta sign-in happens once, on meta's own page. the band only trusts an owner that meta has enrolled, so kinesis needs your account to claim it. the session token lives in your keychain. [enrollment notes](enrollment.md) cover the details.

**forget this band** under **band** clears the band, its key, and your meta sign-in from this mac. a [factory reset](https://www.meta.com/help/ai-glasses/1481163499576351/) on the band is a good idea too, so setup goes smoothly next time: hold its button for about 16 seconds. forget the band under system settings › bluetooth as well. an old entry there can cause pairing issues later. kinesis reminds you of both.

**band** also shows the firmware your band runs. **check for updates…** asks meta what it has for your band, with the sign-in kinesis already keeps, and shows the version, size, and release notes. nothing is installed until you confirm the risk and click install: an update that goes wrong can break the band for good, and there is no way back to an older version. the band needs its charger or 50 % battery. sending takes about 20 minutes, and you can stop until the band installs. so far kinesis has updated one real band. in developer mode, **rehearse** sends and checks everything and then drops it.

turn on **start automatically** under **band** to reconnect and enable controls when kinesis opens. it waits for a live connection and accessibility access. pausing or opening quick setup keeps controls paused for the rest of that run, until you enable them again.

the first launch has a short setup: connect, try a swipe, practice a pinch and turn, and allow mac controls. controls stay paused while you practice; the setup dial never changes your volume or brightness. **quick setup**, the arrow icon at the top right of the window, brings it back anytime. you can skip it too.

choose your hand during setup or under **band**. kinesis reads the band's current setting when it connects. changing hands pauses mac controls, updates the band, and checks the setting again before confirming it. move the band to that wrist, then enable controls when you're ready. swipe directions come directly from the band; the app adjusts its own wrist-turn dial for the selected hand.

**overview** shows your gestures for the app in front, **gestures** holds the assignments, **cursor** and **write** turn on the air cursor and handwriting, and **band** has the connection details. the appearance menu switches between light, dark, and your system setting.

turn on **developer mode** at the bottom of **band** to unlock **readings**. it shows raw sEMG readings across eight channels and lets you record the stream. readings can be toggled on an existing connection. after a disconnection, turn them on again to resume. the battery readout also shows charging status when the band reports it.

**new gestures** on the same page is a guided recording of moves the band has no name for: thumb swipes along the index, middle, and ring finger, a fist, a hand stretched wide open, and nothing at all. it takes about four minutes, and your Mac doesn’t react meanwhile. at the end it shows how often your muscles alone gave the move away, each time judged by a model that never saw that part of the round, and how many of the swipes the band noticed by itself. take the band off, put it on again, and run another round: that one is also judged by what the earlier rounds taught, which is the test that counts. the signals stay in `~/Library/Application Support/Kinesis/Lab` and never leave your Mac. it doesn’t add gestures to your controls yet.

the column on the left keeps a running count of recognized swipes and taps, saved on this mac across launches. duplicate packets and individual dial ticks aren't added to the count.

## controls

everything is selectable in the app. besides windows, tabs, and media there are arrow keys, space, return, scrolling, zoom, back and forward, spotlight, and shortcuts you record yourself. the initial mappings are:

| gesture | action |
| --- | --- |
| thumb swipe left / right | previous / next desktop |
| thumb swipe up | mission control |
| thumb swipe down | dismiss with escape |
| index double tap | play / pause |
| middle double tap | mute / unmute |
| index or middle single tap | unassigned |
| middle hold | unassigned |
| pinch thumb + index, then turn your wrist | volume |

the dial arms once you have held the pinch for about a fifth of a second, so the two presses of a double tap never turn it. letting go of a turn is not counted as a tap. holding the index finger is the dial, so only the middle finger has a hold you can assign. the dial can also control brightness, scroll, zoom, or be turned off. release and pinch again after changing its settings. media controls use the mac's current audio output, including connected airpods. brightness uses the normal brightness keys, so external displays may not respond.

### per app

under **gestures**, **add app** gives one app its own assignments. they apply while that app is in front. anything you leave at **as everywhere** keeps doing what it does in the rest of the mac. browsers start with swipes for tabs and a scrolling dial, keynote and powerpoint with swipes for slides, and music apps with swipes for tracks. change any of it, or remove the app to go back.

### fit to you

under **gestures**, **calibrate** asks for each swipe and tap four times and then for two comfortable wrist turns. nothing reaches the mac meanwhile. the band recognizes gestures by itself and can't be retrained from here, so kinesis corrects what it reports: a gesture that nearly always arrives as another one is put right, a stray gesture that keeps following another is ignored for 0.6 seconds, and the dial is set so one comfortable turn covers its range. a correction is only made when it can't break a gesture that works. the result shows how dependable each gesture is, and the weak ones can be tried again. it is kept per band and wrist. **reset** removes it; the dial's sensitivity stays and can be changed under **pinch**.

desktop and mission control actions use the standard control + arrow shortcuts. those need to be enabled in macos keyboard settings, and desktop switching needs another desktop. dismiss sends escape; outside mission control it can dismiss the current view. window and tab shortcuts act within the current app.

## experiments

**experiments** holds games that play with what the band measures. while one is open and kinesis is in front, gestures go to the game and not to the mac. in another app they do their usual job again.

**air cello** is an instrument. hold thumb and index together to play, raise or lower your arm to change the note, press harder to make it louder and rougher, and turn your wrist to change its colour: outward is brighter, inward darker. pressing and turning are measured from how your hand was when the note began. a tap with the middle finger turns a chord on and off, swipes left and right change the chord, and swipes up and down change the octave. notes always land on the chosen scale.

**fit to you** on its page is optional: five short holds set your lowest and highest note and how hard you press. do it again after putting the band back on, because the electrodes then sit somewhere else. without a band, hold the mouse button on the string and drag.

when the radio link can't keep up, the game stops reading your muscles after about two seconds so notes stay on time. pressing harder then does nothing. open the game again after two minutes to try once more.

after a few pinches, **how to play** also shows how long a pinch takes to become sound: from the first muscle twitch to the band's message, plus the mac's sound output. the time over bluetooth can't be measured and comes on top.

## under the hood

swiftui window and menu bar, corebluetooth for the band connection, and swift decoding of the gesture + motion stream from the poc. developer mode adds raw sEMG readings and local JSONL recording. stale input and duplicate gesture messages are filtered before controls run; reconnects don't replay old gestures.

the app shows which command it sent. that isn't confirmation that another app acted on it. the dial is relative wrist motion, with adjustable sensitivity, rather than a tracked hand pose.

the hand acts out what the band reports, seen from the thumb side the way meta shows these gestures. it pinches for as long as you hold a pinch, turns around the pinch while you turn the dial, and replays a swipe along the index finger. the thumb and the fingertip it meets light up. sixteen dots circle the hand, one for each electrode on the band; while you turn, the ones your wrist points at light up. with reduce motion on, the hand stays still and only lights up. it isn't live finger tracking: the poses are fixed and the band's events choose between them. the mesh comes from [webxr input profiles](https://github.com/immersive-web/webxr-input-profiles), with its mit notice bundled. `scripts/export-hand.py` exports the mesh with its skeleton: the joints, a parent for each, and four bone weights per vertex. [hand reference notes](hand-references.md) cover the research.

the band uses a background-removed [meta product image published by gizmodo](https://gizmodo.com/metas-smart-glasses-now-have-a-screen-and-a-magic-wristband-2000659760); it isn't a 3d model.

```sh
swift test -Xswiftc -warnings-as-errors
```

[protocol notes and source](protocol.md).

## release files

```sh
./scripts/release.sh
```

this checks the code, builds the app, and writes a source archive and a local app archive under `dist/release/`. local recordings, preferences, research copies, and signing credentials stay out of those archives. [release notes](release-notes.md).

the local app archive stays separate from the public dmg. to make a public release, choose a developer id application identity and notarize the app first. `asc` uses your configured apple api credentials.

```sh
KINESIS_SIGNING_IDENTITY="Developer ID Application: your name (team id)" ./scripts/build.sh
ditto -c -k --keepParent dist/Kinesis.app dist/Kinesis-notary.zip
asc notarization submit --file dist/Kinesis-notary.zip --wait
xcrun stapler staple dist/Kinesis.app
./scripts/dmg.sh dist/Kinesis.app
```

the dmg script requires a stapled app, adds the applications shortcut, signs and notarizes the disk image, and checks gatekeeper before writing `dist/Kinesis-<version>.dmg`. both the app and the disk image carry notarization tickets for offline installation. set `KINESIS_SIGNING_IDENTITY` for this script too if more than one developer id identity is installed.
