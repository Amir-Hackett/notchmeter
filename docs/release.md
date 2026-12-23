# Releasing Notchmeter

A local `scripts/build.sh` build is ad-hoc signed, or signed with the local identity from `scripts/signing-identity.sh`
when that exists: it runs on the Mac that built it, Gatekeeper refuses it anywhere else, and with the ad-hoc signature
the in-app updater stays off. A release is different in four ways, and `scripts/release.sh` does all four:

1. **Universal binary** (arm64 + x86_64), one SwiftPM slice per architecture, joined with `lipo`.
2. **Developer ID signature with the hardened runtime**, applied inside out: Sparkle's XPC services and helpers, then
   the framework, then the app. Then the app is **notarised** with `notarytool` and the ticket **stapled**.
3. **A DMG** (`dist/Notchmeter.dmg`, volume "Notchmeter", with an Applications shortcut), itself signed, notarised and
   stapled.
4. **A Sparkle appcast** (`dist/appcast.xml`) signed with the EdDSA key and checked, before anything is published,
   against the `SUPublicEDKey` the app carries, with **delta updates** (`dist/Notchmeter<build>-<older build>.delta`)
   from the builds the previous feed offers ([Delta updates](#delta-updates)).

All of them are hosted as GitHub Release assets. The app's feed is
`https://github.com/Amir-Hackett/notchmeter/releases/latest/download/appcast.xml`, which GitHub resolves to the
`appcast.xml` of the newest non-prerelease release, so every release uploads the whole feed and each item inside it
points at that version's own `Notchmeter.dmg`, and at the deltas uploaded beside it.

Nothing here needs Xcode; the Command Line Tools carry `codesign`, `notarytool`, `stapler`, `hdiutil` and `lipo`. The
one optional thing that does is the Liquid Glass icon for macOS 26, which CI compiles when its runner has an Xcode 26
and every other build leaves out ([The icon](#the-icon)).

## Release notes

Sparkle shows an update's release notes in its alert, and since 0.7.0 they ride inside the appcast item rather than
behind a link. Write them as Markdown in `docs/release-notes/<version>.md` before tagging: `release.yml` exports
`RELEASE_NOTES=docs/release-notes/<version>.md` when that file exists and is not empty, and `scripts/release.sh`
copies it beside the DMG as `dist/Notchmeter.md` (generate_appcast matches notes to an archive by basename; any
`Notchmeter.html`, `.txt`, `.md` or `.markdown` left in `dist/` by an earlier run is removed first so it cannot win),
passes `--embed-release-notes`, and then asserts that this build's `<item>` carries a `<description
sparkle:format="markdown">`; `scripts/appcast-check.swift verify … --notes markdown` checks the same from the parsed
XML, on the enclosure's own item, and that the description is not empty. A `.html` fragment or a `.txt` file works
the same way (`sparkle:format` absent or `plain-text`). Unset, the item carries only the link to the GitHub release
page, and the script fails if a `<description>` turned up anyway, which would mean a stray notes file.

What Sparkle renders (2.9, macOS 12 and later, so on the app's macOS 15 floor): headings, paragraphs, bullet and
numbered lists, block quotes and code blocks. Tables and images are not drawn, so keep them out; links render but the
alert is not a browser. The file is also a good body for the GitHub release, which the workflow otherwise fills with
`--generate-notes`. A missing file does not fail a release, on purpose: the guard in `release.yml` warns and ships
without notes rather than failing after notarisation has been spent. `.claude/skills/release/SKILL.md` checks for the
file in its preflight, so a tag cut through it never ships without them.

## Delta updates

An update is about eleven megabytes as a DMG and about one as a delta: the difference between the installed build and
the new one, which Sparkle downloads when the installed copy is exactly the build the delta was made from. When it is
not, or the delta fails to apply, Sparkle falls back to the full DMG, so a missing or unusable delta costs a download
and nothing else.

`scripts/release.sh` makes them from the DMGs `PREVIOUS_APPCAST` points at, up to three, newest first: exactly what
installed copies were offered, whichever release each lives on. Each is downloaded from its enclosure URL and checked
against the length and `sparkle:edSignature` its item carries before it is used, and one that fails is left out with
a line saying so. They are diffed against the new DMG in `build/deltas/`, not in `dist/`, and that is the one thing
here that is not obvious: `generate_appcast` rewrites the item of every archive it finds whose version is already in
the feed, setting the enclosure URL from `--download-url-prefix` (this release's tag, where the older DMG is not) and
dropping the release notes it has no file for. So the deltas come from a run of their own with `--versions <this
build>` and `--maximum-deltas 3`, and `scripts/appcast-check.swift add-deltas` copies that run's `<sparkle:deltas>`
into this build's item in the real feed; nothing else in the feed changes. A delta's URL is relative to its item's
enclosure, so the files are uploaded to the new release beside its DMG, and `release.yml` uploads every
`dist/*.delta` with the DMG and the feed. Items carried over from earlier feeds keep their own deltas, which stay on
their own releases.

`appcast-check.swift verify … --deltas <count>` then requires the new item to carry exactly the deltas that were
made, each served from beside the DMG's URL, each file present in `dist/` at the length the feed gives, and each
signature valid under `SUPublicEDKey`. A delta is checked by the copy it applies to, with the key that copy carries;
the key never changes ([Sparkle signing key](#4-sparkle-signing-key)), so that is the same key.

With no `PREVIOUS_APPCAST`, or none of its DMGs usable, the release has no deltas and says so. If the delta run
itself fails, a real release warns (a `::warning::` in CI) and ships the feed without them, since notarisation has
been spent by then. A **dry run** cannot use the published DMGs, which carry the real public key where it signs with
a throwaway one; it makes a stand-in instead, this same build stamped one build lower and signed with the throwaway
key, so the whole path runs offline and fails the dry run if any step of it breaks. Its delta is a few kilobytes and
is never uploaded: the unsigned workflow path publishes the DMG alone.

## Try it now: the dry run

```bash
scripts/release.sh --dry-run
```

This runs every step with an ad-hoc signature, no hardened runtime (its library validation needs a Team ID, which an
ad-hoc signature lacks), no notarisation, and a throwaway appcast key stamped into the app the way the real key will
be. It leaves a mountable `dist/Notchmeter.dmg`, a signed `dist/appcast.xml` that verifies against that throwaway
key, and one delta from a stand-in older build ([Delta updates](#delta-updates)), so the pipeline is proved on a Mac
with no Apple Developer account and no network; it produces nothing you can ship.

## Testing an unsigned build

The CI artifact and a `--dry-run` DMG are ad-hoc signed; a `scripts/build.sh` build is ad-hoc signed too, or signed with the local self-signed identity from `scripts/signing-identity.sh`, which another Mac trusts no more. Gatekeeper refuses all of them on any Mac but the one that built it. On macOS 15 (Sequoia) and later, right-click › Open no longer bypasses that. The two routes that work: launch it once and let it be refused, then System Settings › Privacy & Security › *Open Anyway*; or clear the quarantine attribute first, `xattr -d com.apple.quarantine /Applications/Notchmeter.app` (`brew install --cask --no-quarantine` does the same for the tap). A quarantined copy launched from Downloads or the DMG runs App-Translocated, from a random read-only path; the app detects that and offers to move itself to /Applications, and `--smoke` prints the bundle path and whether it is translocated. The README carries the same two paragraphs for users. The notarised release needs none of this.

## One-time setup

### 1. Apple Developer Program

Enrol at <https://developer.apple.com/programs/enroll/> (US$99 a year). Notarisation and Developer ID certificates
need a paid membership; nothing below works without it. Note the ten-character Team ID shown at
<https://developer.apple.com/account> under Membership details.

### 2. Developer ID Application certificate

Without Xcode the certificate comes from the website:

1. Keychain Access → Certificate Assistant → *Request a Certificate From a Certificate Authority…*, saved to disk with
   your email and name and no CA address.
2. <https://developer.apple.com/account/resources/certificates/add> → *Developer ID Application* → upload the request →
   download the `.cer` → double-click it into the login keychain.
3. Check it: `security find-identity -v -p codesigning` lists `Developer ID Application: Your Name (TEAMID)`. That
   whole string is `DEVELOPER_ID_APP`.

If `codesign` later says *unable to build chain to self-signed root*, install Apple's *Developer ID - G2* intermediate
from <https://www.apple.com/certificateauthority/>.

**The time-sensitive notifications capability, and why the release does not claim it.** `scripts/Notchmeter.entitlements`
asks for `com.apple.developer.usernotifications.time-sensitive`, which would let the *waiting for you* and *limit hit*
notifications break through a Focus. The release no longer signs with it, and the file is kept only for the day it can
be used.

This paragraph used to say that without the capability on the App ID, macOS would deliver those notifications at the
ordinary level and log the missing entitlement once. That is wrong, and v0.2.0 shipped on the strength of it. An
entitlement in the `com.apple.*` namespace is **restricted**: an app claiming one outside the App Store must carry a
provisioning profile granting it, at `Contents/embedded.provisionprofile`. Nothing in this pipeline makes one. macOS
refused to launch the app on every Mac, with `amfid` logging `No matching profile found` (`AppleMobileFileIntegrityError`
`-413`), and `codesign --verify`, notarisation and `spctl` all passed it, because none of them check this.

**To claim it, in order.** The pipeline supports it; what is missing is the profile.

1. <https://developer.apple.com/account/resources/identifiers/list> → `com.amirhackett.notchmeter` (register it as an
   explicit App ID if only a wildcard exists) → tick *Time Sensitive Notifications* → Save.
2. <https://developer.apple.com/account/resources/profiles/add> → under Distribution, **Developer ID** → that App ID →
   your Developer ID Application certificate → download the `.provisionprofile`.
3. `base64 -i ~/Downloads/Notchmeter.provisionprofile | gh secret set PROVISION_PROFILE_BASE64 --repo Amir-Hackett/notchmeter`
4. Tag as usual. With that secret set, `release.yml` writes the profile to a file, `release.sh` copies it into the
   bundle as `Contents/embedded.provisionprofile` and signs with `scripts/Notchmeter.entitlements`. Without it, the
   app is signed with no entitlements and the notices arrive at the ordinary level. Locally, pass the path yourself:
   `PROVISION_PROFILE=~/Downloads/Notchmeter.provisionprofile scripts/release.sh`.
5. Install the DMG and open it before making the release latest. That is *Each release* step 4, and it is not
   optional; the workflow now publishes a prerelease precisely so that step has somewhere to happen.

**Three gates now stand where there were none.** `release.sh` fails the build if the signed app claims an entitlement
under `com.apple.*` that no profile in the bundle grants, naming the key; it then starts the signed app and fails
if macOS kills it at exec, which is what a rejected entitlement looks like from outside; and `release.yml` publishes
every `v*` tag as a **prerelease**, so `releases/latest` - the feed installed copies update from, and what `brew`
installs - cannot move to a build nobody has opened. None existed for v0.2.0.

The launch gate has one honest blind spot, and it does not fail the build for it. A `--dry-run` signs ad hoc, an
ad-hoc signature carries no Team ID, and a profile grants its entitlements to one team, so an ad-hoc build claiming a
restricted entitlement is refused by AMFI however sound the release is. With `PROVISION_PROFILE` set, a dry run says
so and skips that check rather than reporting the v0.2.0 error for a build that was never going to launch. The
entitlement check still runs, and the launch check runs for real on every signed build.

None of them replaces opening the app: they catch this class of fault, not the next one.

### 3. Notarisation credentials

Use an App Store Connect API key rather than your Apple ID; it has no two-factor prompt, so the same key works locally
and in CI.

1. <https://appstoreconnect.apple.com/access/integrations/api> → *Team Keys* → generate a key with the *Developer*
   role. Download the `AuthKey_<KEYID>.p8` (it can be downloaded once) and note the Key ID and the Issuer ID shown on
   that page.
2. Store it under a profile name once:

   ```bash
   xcrun notarytool store-credentials notchmeter --key ~/Downloads/AuthKey_KEYID.p8 --key-id KEYID --issuer ISSUER-UUID
   ```

   The profile name is `NOTARY_PROFILE`. (`--apple-id you@example.com --team-id TEAMID --password <app-specific
   password>` works too if you prefer an Apple ID.)

### 4. Sparkle signing key

The key exists. `scripts/Info.plist` carries its public half as `SUPublicEDKey`, the v0.1.0 appcast is signed with its
private half, and every installed copy verifies updates against it. **Never generate a second one.** A build signed
with a new key is refused by every copy already installed, there is no way to tell them the key changed, and the
updater does not recover from it; that is the one mistake this pipeline cannot undo.

Sparkle's tools come with the package; any `swift build` leaves them under `.build/artifacts/sparkle/Sparkle/bin/`.
On the Mac that made the key, `generate_appcast` reads it from the login keychain and `scripts/release.sh` needs
nothing. On any other Mac, hand the script the backed-up export instead of running `generate_keys`:

```bash
SPARKLE_KEY_PATH=~/sparkle-private-key.txt DEVELOPER_ID_APP="..." NOTARY_PROFILE=notchmeter scripts/release.sh
```

The export was made on the original Mac with `generate_keys -x ~/sparkle-private-key.txt`, and the same command
re-exports it from that keychain. Keep it outside the repository, for instance in a password manager. It is the only
key that can sign an update for every copy already installed. Lose it and existing users can never be updated in place
again; leak it and anyone can push them a build. Never commit it; `dist/` and `build/` are ignored, and
`~/sparkle-private-key.txt` should not be near the repo at all.

`scripts/release.sh`, `scripts/appcast-check.swift` and `--smoke` all check that `SUPublicEDKey` decodes to 32 bytes,
and the appcast is verified against it before anything is published.

### 5. GitHub Actions secrets

`.github/workflows/release.yml` runs on every `v*` tag. With these repository secrets it signs, notarises and
publishes - always as a **prerelease**, whatever it finds; promoting it to latest is a separate deliberate step once
the DMG has been installed and opened. Without them it publishes an unsigned DMG as a prerelease, says so in the job
summary, and refuses to touch a release that already exists. Optional only if every release is published by hand (path b in "Each release").
Whether all seven exist is reported, by name and never by value, in the summary of the *release secrets present* job
of `.github/workflows/secrets.yml` on every push, so it is known before a tag, not from one.

| Secret | Value |
|---|---|
| `DEVELOPER_ID_APP` | the identity string, `Developer ID Application: Your Name (TEAMID)` |
| `DEVELOPER_ID_APP_P12` | the certificate and private key exported from Keychain Access as `.p12`, base64: `base64 -i developer-id.p12 \| gh secret set DEVELOPER_ID_APP_P12` |
| `DEVELOPER_ID_APP_P12_PASSWORD` | the password chosen at export |
| `NOTARY_API_KEY` | the contents of `AuthKey_KEYID.p8`: `gh secret set NOTARY_API_KEY < AuthKey_KEYID.p8` |
| `NOTARY_API_KEY_ID` | the Key ID |
| `NOTARY_API_ISSUER` | the Issuer ID |
| `SPARKLE_PRIVATE_KEY` | the exported key: `gh secret set SPARKLE_PRIVATE_KEY < ~/sparkle-private-key.txt` |

## Each release

1. Bump `CFBundleShortVersionString` in `scripts/Info.plist`, and `version` in `plugin/.claude-plugin/plugin.json` to the
   same string (`ReleasePackagingTests` holds the two equal), write `docs/release-notes/<version>.md`
   ([Release notes](#release-notes)), and commit. The release refuses to build if the tag and
   the plist disagree. `CFBundleVersion`, which Sparkle compares, is stamped from `git rev-list --count HEAD`, so it
   only grows and is the same number locally and in CI for the same commit. Build from the commit you tag: v0.1.0 was
   built from a branch three commits past its tag, which is why it shipped as build 89 while the tag counts 86.
2. Build:

   ```bash
   curl -fsSLo previous-appcast.xml https://github.com/Amir-Hackett/notchmeter/releases/latest/download/appcast.xml  # keeps older items in the feed, and is where the deltas come from; skip for the first release
   DEVELOPER_ID_APP="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=notchmeter PREVIOUS_APPCAST=previous-appcast.xml scripts/release.sh
   ```

   `SPARKLE_KEY_PATH=~/sparkle-private-key.txt` uses the exported key instead of the keychain.
   `RELEASE_NOTES=docs/release-notes/<version>.md` embeds the notes in the appcast item ([Release notes](#release-notes));
   the workflow sets it by itself from the tag. Notarisation usually takes one to five minutes; the script
   waits and fails loudly with the `notarytool log` command if Apple rejects the build.

   **A beta** is the hand path only; the workflow ignores a tag with a hyphen in it. Set `CFBundleShortVersionString`
   to the beta's version (`0.2.0-beta.1`) and build with `scripts/release.sh --channel beta`, which writes
   `<sparkle:channel>beta</sparkle:channel>` into the new appcast item, so only copies with *Beta updates* on
   (Settings › General › Updates; `Updater.swift`, `allowedChannels`) are offered it and everyone else keeps the last stable
   item. Then publish the DMG as a prerelease, and put the merged appcast (`PREVIOUS_APPCAST` plus the beta item)
   onto the current stable release, because the feed is the newest non-prerelease's `appcast.xml`:

   ```bash
   gh release create v0.2.0-beta.1 dist/Notchmeter.dmg dist/*.delta --prerelease --target <commit> --title "Notchmeter 0.2.0 beta 1"
   gh release upload v0.1.0 dist/appcast.xml --clobber   # the stable release releases/latest resolves to; the one deliberate --clobber
   ```

   The script prints these two commands, filled in, when `--channel` is set.
3. Publish, one way or the other and never both. Two publishers on one tag used to be how a notarised DMG got replaced; the workflow now refuses (signed) or stands down (unsigned) when a `Notchmeter.dmg` is already on the release, and uploads without `--clobber`, so the second publisher fails rather than replaces. Still: pick one.

   - **Secrets set (step 5)**: `git tag v0.2.0 <commit> && git push origin v0.2.0`, naming the commit the script
     built from (it prints it). The workflow rebuilds from the tag, signs, notarises and creates the release with the
     DMG and the appcast (it fetches the previous appcast itself), **as a prerelease**: nothing is offered to an
     installed copy until step 4 promotes it. The local build was the rehearsal; do not `gh release create` as well.
   - **No secrets**: `gh release create v0.2.0 dist/Notchmeter.dmg dist/*.delta dist/appcast.xml --target <commit> --title "Notchmeter 0.2.0" --generate-notes`,
     again naming the commit the script built from: without `--target`, a tag that does not exist yet is created on the
     default branch, which may have moved since the build. That creates the tag as well; the workflow it fires builds,
     finds a published release and stands down without touching it, green.

   The script ends with the same two commands, filled in, naming each delta it made (zsh refuses a `dist/*.delta` that
   matches nothing, so copy its line rather than this one when there are none). Either way the workflow never replaces a `Notchmeter.dmg`
   that is already on a release, and it uploads without `--clobber`, so a race with another publisher fails rather than
   deletes: publishing again means a new tag, or deleting the asset first, on purpose.
4. **Install the DMG and open it, then promote.** This is the only step that runs the app, and it is the step v0.2.0
   needed: that build passed `codesign --verify`, notarisation, `spctl`, its checksum, its appcast signature and
   `lipo`, and could not start on any Mac. The release is a prerelease until this passes.

   ```bash
   gh release download v0.2.0 --pattern Notchmeter.dmg --dir /tmp/nm-verify --clobber
   hdiutil attach /tmp/nm-verify/Notchmeter.dmg -nobrowse -quiet
   pkill -x Notchmeter || true; rm -rf /Applications/Notchmeter.app
   cp -R /Volumes/Notchmeter/Notchmeter.app /Applications/; hdiutil detach /Volumes/Notchmeter -quiet

   spctl --assess --type execute --verbose=2 /Applications/Notchmeter.app   # accepted, source=Notarized Developer ID
   xcrun stapler validate /Applications/Notchmeter.app
   /Applications/Notchmeter.app/Contents/MacOS/Notchmeter --cli --help; echo "exit $?"
   open -a Notchmeter && sleep 5 && pgrep -U "$(id -u)" -x Notchmeter
   ```

   **`exit 137` is macOS killing it at exec.** Do not promote; check `log show --predicate 'process == "amfid"'
   --last 5m` and ship a new patch version. `pgrep` printing nothing means it launched and died: also a stop. Only
   when both are clean:

   ```bash
   gh release edit v0.2.0 --prerelease=false --latest
   ```

   A tagged prerelease nobody promoted costs nothing. `.claude/skills/release/SKILL.md` runs this whole procedure.
5. Confirm the feed moved: `curl -fsSL <feed> | grep sparkle:version`. Installed copies check once a day
   (`SUScheduledCheckInterval` 86400) and on *Options → Check for Updates…*.
6. The tap follows on its own: `Amir-Hackett/homebrew-tap` runs `bump-notchmeter.yml` every 30 minutes, reads the latest promoted release, downloads its DMG and points `Casks/notchmeter.rb` at its version and sha256; a prerelease never reaches it, because `releases/latest` never resolves to one. Start it at once with `gh workflow run bump-notchmeter.yml -R Amir-Hackett/homebrew-tap` and watch that run to its end (`gh run list -R Amir-Hackett/homebrew-tap --workflow=bump-notchmeter.yml --event workflow_dispatch --limit 1` names it; `gh run watch <id> -R Amir-Hackett/homebrew-tap --exit-status` fails if it does), and give `packaging/homebrew/notchmeter.rb` the same version and sha256 (the script prints the sum; on path a it is in the job summary). Then `brew update && brew upgrade --cask notchmeter` and check `brew list --cask --versions notchmeter` names the new version: an upgrade that exits cleanly proves nothing on its own, which is how this Mac stayed on 0.7.8 through the 0.7.9 release. The tap is what users install from, not this repository's copy.
7. Add the release's row to `docs/release-state.md` in the private `Amir-Hackett/notchmeter-internal` repository: the tag's commit, the date promoted, whether it was launched from /Applications before promotion, the tap commit, and what went wrong.

### Verifying on a clean Mac

```bash
spctl --assess --type execute --verbose=2 /Applications/Notchmeter.app   # accepted, source=Notarized Developer ID
xcrun stapler validate /Applications/Notchmeter.app
codesign --display --verbose=4 /Applications/Notchmeter.app 2>&1 | grep -E 'Authority|flags'   # runtime flag, Developer ID chain
/Applications/Notchmeter.app/Contents/MacOS/Notchmeter --smoke | grep updater   # updater: active; never started under --smoke
```

The gate the app applies before starting Sparkle is in `Sources/Notchmeter/Updater.swift`: an https `SUFeedURL`, an
`SUPublicEDKey` that decodes to 32 bytes, and a code signature that names a certificate (read with
`SecCodeCopySigningInformation`; the ad-hoc signature of a local build names none). `/usr/bin/log show --predicate
'subsystem == "com.amirhackett.notchmeter" and category == "updater"' --last 10m` shows the verdict of a normal launch.

## The icon

Two icons, one source of truth each. The classic one is drawn by `scripts/make-icon.swift` at build time into
`build/AppIcon.iconset`, folded by `iconutil` into `AppIcon.icns`, copied into `Contents/Resources` and named by
`CFBundleIconFile` in `scripts/Info.plist`; it is what every macOS before 26 shows, what `scripts/site-assets.sh`
copies to the site, and what a macOS 26 Mac falls back to. It needs nothing but the Command Line Tools.
`docs/media/icon-512.png` and `docs/media/icon-1024.png`, the transparent squares directory listings ask for (at least
280 pixels, which the site's 256-pixel mark is not), are its `icon_512x512.png` and `icon_512x512@2x.png` read back out
of that `.icns`:

```bash
swift scripts/make-icon.swift build/AppIcon.iconset && iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
iconutil -c iconset build/AppIcon.icns -o build/icns-check.iconset
cp build/icns-check.iconset/icon_512x512.png docs/media/icon-512.png
cp build/icns-check.iconset/icon_512x512@2x.png docs/media/icon-1024.png
```

The Liquid Glass one for macOS 26 (Tahoe) is an Icon Composer document, `packaging/AppIcon.icon`, compiled by Xcode 26's `actool` into `Contents/Resources/Assets.car`, which `CFBundleIconName` points at. Two things make that awkward, and both are handled. The Command Line Tools this repository otherwise needs have no `actool` at all (`xcrun --find actool` exits 72), and Xcode 26's `actool` **crashes when it runs on macOS 15**: the asset agent dies with `IBPlatformToolFailureException … (AssetCatalogAgent-AssetRuntime)` however sound the document, which was settled by compiling the same document and a minimal control on both runners — macOS 15 crashed on both, macOS 26 compiled both. So `release.yml` has an `icon` job that runs on a **macOS 26 runner**, compiles the document there and uploads the car; the release job downloads it and hands the path to `scripts/build.sh` as `ICON_ASSETS_CAR`, which is also how you can pass a car compiled anywhere else. `build.sh` falls back to running `actool` itself when the selected developer directory has one, and to nothing at all when it does not: a developer build without Xcode is exactly the build it was before, `.icns` only, and the icon job failing, or never being given a macOS 26 runner and being cancelled by GitHub, leaves a release carrying the hand-drawn `.icns` rather than stopping it (the release job runs under `always()` for the second case, which stopped v0.9.41 seven times). `CFBundleIconName` is added to the bundle's `Info.plist` only when a car was actually copied in, never to `scripts/Info.plist`, so the plist never names an asset the bundle does not hold. The flattened `AppIcon.icns` `actool` writes beside the car is not copied, since the hand-drawn one under `CFBundleIconFile` is the better fallback.

`packaging/AppIcon.icon` is written by hand rather than by Icon Composer: the document is a folder holding `icon.json` and an `Assets/` folder of layer images, the same shape every shipping app's document has, so nothing about it needs the app. `scripts/make-icon-layers.swift` draws the layers from the same geometry as `make-icon.swift` — the notch, the ring's track and its arc, each a 1024-pixel PNG with alpha, and the track and arc again in white for the tinted appearances — and `icon.json` names them: a dark solid fill for the tile (transparent under the tinted appearance, which is how those icons show the wallpaper through), one group, glass on the two terracotta layers and not on the notch, the track at 22 % opacity, `supported-platforms` with squares only since there is no watch face. Re-render the layers with `swift scripts/make-icon-layers.swift packaging/AppIcon.icon/Assets` after changing the geometry; edit `icon.json` by hand for anything else (Icon Composer opens it too, and saves the same file). `ReleasePackagingTests` pins that every image the document names exists, is a 1024-pixel PNG with alpha, and that nothing else sits in `Assets/`. The name is the asset name and must stay `AppIcon` to match `CFBundleIconName` and `--app-icon`. After a CI build with it:

```bash
assetutil --info build/Notchmeter.app/Contents/Resources/Assets.car | grep -iE 'iconstack|MultiSized'
plutil -p build/Notchmeter.app/Contents/Info.plist | grep CFBundleIcon      # both CFBundleIconFile and CFBundleIconName
codesign --verify --deep --strict build/Notchmeter.app                       # the car is inside the sealed resources
```

and look at the result on a macOS 26 Mac (the glass icon) and a macOS 15 one (the `.icns`). The deployment target
stays 15.0: `--minimum-deployment-target` is read from `LSMinimumSystemVersion`, and generate_appcast copies that
into `sparkle:minimumSystemVersion`, so a Tahoe icon never narrows who is offered the update.

## Homebrew

`packaging/homebrew/notchmeter.rb` is the cask. homebrew/cask's acceptance policy
(<https://docs.brew.sh/Package-Acceptance-Policy>) wants a repository at least 30 days old with 30 forks, 30 watchers
or 75 stars for a general submission, and 90 forks, 90 watchers or 225 stars for a self-submission by the owner. Until
then, the tap works for everyone today: the cask is published from `Amir-Hackett/homebrew-tap` (a copy of `packaging/homebrew/notchmeter.rb`) at
`Casks/notchmeter.rb`, and users run `brew tap Amir-Hackett/tap && brew trust --cask Amir-Hackett/tap/notchmeter &&
brew install --cask notchmeter`. The trust step is Homebrew's own: it refuses to load a cask from a tap outside
homebrew/cask until told to, and an install that skips it fails with the command to run. When the gate is
met, `brew bump-cask-pr` or a pull request to homebrew/cask with the same file.

## Troubleshooting

- *notarytool: Invalid* — `xcrun notarytool log <id> --keychain-profile notchmeter` names the file and the reason;
  the usual ones are a missing `--timestamp` or hardened runtime on a nested binary, both of which the script applies.
- *Sparkle: "The update is improperly signed"* on users' Macs — the appcast was signed with a key other than the one
  behind `SUPublicEDKey`. `scripts/release.sh` checks this before it finishes; if it passed, the feed was edited by
  hand afterwards. Regenerate with the same key.
- *Options menu has no "Check for Updates…"* — the gate is closed; `--smoke` prints why on its `updater:` line.
- *A check looks like nothing happened, and the panel stops responding* — Sparkle's windows are ordinary ones and the
  panel draws at screen-saver level, so every one of them opens underneath it; the alert Sparkle runs modally then
  holds the app while it is invisible. The panel is held closed for as long as a session is on screen (`UpdateSession`
  in `Updater.swift`, `PanelHolds` in `NotchController.swift`) and the Settings window steps down to the ordinary
  level while it lasts (`standAside`). To see the state a report like that describes:
  `CGWindowListCopyWindowInfo` lists the alert at layer 8 under the panel at layer 1000.
- *A GitHub Actions release is marked prerelease and unsigned* — at least one secret from the table is missing; the
  job summary lists which.
