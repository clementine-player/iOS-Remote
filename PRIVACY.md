# Privacy policy

Clementine Remote controls the Clementine music player over your local network. It has no
analytics, advertising or tracking. The only things that ever reach us are a crash report, when
you say so, and the pushes described below, which we pass on without keeping.

- **Local network.** The app only connects to the Clementine you choose, found on your local
  network or by its address. iOS asks you before the app can look for it.
- **Background updates.** While the phone is charging, the app connects to the last Clementine
  you used to update the music you keep on the phone. You can turn this off in Settings, with
  *Update kept music in the background*.
- **Pushes.** With the same setting on, a Clementine you've paired with can wake the app when you
  change there what the phone keeps. The app gives that Clementine the address Apple gave it for
  pushes to this phone. Clementine sends each push to our server, which passes it to Apple. Only
  the phone can read what a push says, which is just that there's something to collect: it says
  nothing about your music. We don't keep the address or the push; the server's log has when it
  came and the internet address of your Clementine. Turning the setting off ends it.
- **Camera.** If you allow it, the app uses the camera to scan the pairing code Clementine
  shows. It only reads the code in the picture, on the device; pictures aren't kept or sent
  anywhere.
- **Storage.** The app keeps the address of your Clementine and its settings on your device.
  Songs you download from Clementine are saved in the app's folder, which you can see in the
  Files app.
- **Links** in the About screen open in your browser.
- **Crash reports.** If the app crashes, the next time it starts it asks whether to send a
  report about the crash to Clementine's developers, so they can fix it. Nothing is sent unless
  you agree, and you're asked again each time. The report says what the app was doing when it
  crashed: the code it was running, and any message it gave as it crashed. It says what device
  it was on: its model, its iOS version, language and time zone, and the state of its memory,
  storage and battery. It doesn't include your name, what you did in the app, or the address of
  your Clementine. Reports are sent to [Sentry](https://sentry.io), which stores them for us in
  the EU, without the IP address they were sent from, and deletes them after at most 90 days.
  They're used only to fix crashes. You can turn the question off in Settings, under
  Advanced; turning it off deletes reports that haven't been sent.

Nothing else leaves your device except the commands and requests sent to your own Clementine.

Questions: open an issue at https://github.com/clementine-player/iOS-Remote/issues
