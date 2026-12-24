# arc-alive

For those seeking to continue using the legendary Arc browser... Removes the account locks and updates Chromium to the latest (currently 159.0.8154.113)

arc-alive is not affiliated with BCNY and no support is offered

**Installation is just one command—if you don't have Arc installed yet, it downloads it for you. Otherwise, it patches your existing Arc (provided it's on a new enough version)**

```sh
curl -fsSL https://arc.axu.dev/install | bash
```

## So how does it work?

The patches to Arc are minimal. You'll find dozens of projects claiming to remove the login screen from Arc so you can keep using your favorite browser.

However, removing the gate is only part of the equation. BCNY locked Arc from continued use because of the security implications of using an out-of-date browser engine.

[arc-alive ships its own Chromium engine that is kept up to date consistently](https://github.com/AdamEXu/arc-alive-engine)

See the [releases](https://github.com/AdamEXu/arc-alive/releases) to see roughly how fast we update :) It's even faster security patches than Dia!

## Disclaimer

This is very much a short term fix, please try to move your setup to an alternative ASAP, this is only to help ease the transition a bit (I will be updating this for the foreseeable future based off the limited metrics I have)

No, there is no telemetry or anything, the only statistic I have is the number of people who download it, which is provided through GitHub :)

I am not liable for any issues you encounter with arc-alive. If you do encounter any issues, do report as an issue here on the GitHub, but I am not obliged to fix issues.

As always, stay safe out there!

Like Arc? [Try Cra!](https://crabrowser.app/)
