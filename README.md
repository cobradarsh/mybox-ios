# MyBox

A streaming app for iPhone (iOS 16.0 and later, installed with TrollStore) that plays what Stremio-style add-ons find:
catalogs, details and episodes from Cinemeta, subtitles from OpenSubtitles, streams from any add-on you add by its
manifest link. Web links and torrents both play (torrents through a small engine built on
[anacrolix/torrent](https://github.com/anacrolix/torrent) that serves the video to VLC on 127.0.0.1).
MyBox has no catalog or sources of its own and ships with no stream add-ons.

- `App/` SwiftUI app (iOS 16 APIs only), player on [MobileVLCKit](https://code.videolan.org/videolan/VLCKit)
- `engine/` Go torrent engine, built as a static library (`engine/build_ios.sh`)
- `build.sh` builds the IPA with Xcode (no project file); CI does it all on every push (`.github/workflows/build.yml`)
- `tools/phone.sh` installs the IPA on the phone over SSH and runs the test hooks

Test hooks are off unless `Library/Caches/mb-diag` exists in the app's data container at launch:
`mybox://_diag/<state|player|addon?url=|play?url=|torrent?ih=|seek?ms=|controls|close|tab?i=|open?type=&id=|back|dismiss|snapshot?name=>`,
results in `Library/Caches/mb-diag.log`.
