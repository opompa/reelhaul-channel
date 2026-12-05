# ReelHaul rules pack

This repository holds the two small files a ReelHaul install fetches on its own. It is public on purpose: an
installed app has to be able to download a fix without a password.

- `channel.json` is what the app reads at open. It names the current rules version, the link to download the
  rules from, and their SHA-256. The app only takes the new script if the bytes match that digest.
- `save-post.ps1` is the rules themselves: how a link is turned into files and folders on your disk.

When a site changes and downloads break, this repository gets a commit - not a new installer. The published
channel is served with `Cache-Control: max-age=300`, so a change is visible to every install within five
minutes, and the app checks when you open it.

To undo a published rules change, revert the commit of `save-post.ps1` and re-publish `channel.json` built from
the reverted script; the digest changes, so installs pick it up like any other update. Nothing here needs
signing: the digest check is what stands in for it, and the transport is https.
