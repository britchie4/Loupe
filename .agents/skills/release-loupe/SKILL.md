---
name: release-loupe
description: Release a new version of Loupe. Covers the version bump, the signed and notarized disk image, the GitHub release, and the update feed entry that sends the update to existing users. Use when Brent asks to release, ship or "prep the release" of Loupe.
---

# Releasing Loupe

A release has two halves. The first is private and safe to do alone: bump the version, build, sign, notarize and package. The second is public: the GitHub release (new downloads get it at once) and the update feed (existing users get it through **Check for Updates…** once the feed pull request is merged). **Stop after the private half and ask Brent before publishing.** "Prep the release" means the private half only.

## Before you start

- The features are merged into `main`. The website (`docs/index.html`) and README publish from `main` as soon as they're merged, so copy that describes new features goes live before the release does. Release soon after merging it.
- Pick the version: minor (2.3.0) for new features, patch (2.3.1) for fixes only. The build number goes up by one every release.
- Release files live in the **main checkout's** `build/release-X.Y.Z/` (untracked). Keep earlier release folders: each disk image is built from the one before it. From a worktree, write to that folder by its absolute path.
- Read the last release's pull request (`gh pr list --search "Release Loupe" --state merged`) and its notes in `build/release-<previous>/release-notes.md`.

## Private half

1. **Branch and bump.** Branch `release-X.Y.Z` from `origin/main`. In `Config/Shared.xcconfig` set `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`. Commit as "Bump version to X.Y.Z (build N)".

2. **Archive.** `xcodebuild -workspace Loupe.xcworkspace -scheme Loupe -configuration Release -archivePath "$R/Loupe.xcarchive" archive > "$R/archive.log" 2>&1`, where `$R` is the release folder. Look for `ARCHIVE SUCCEEDED`.

3. **Export the signed app.** `xcodebuild -exportArchive -archivePath "$R/Loupe.xcarchive" -exportPath "$R/export" -exportOptionsPlist <plist>`. Earlier exports leave a copy of the plist at `build/release-<previous>/export/ExportOptions.plist`; it says `method` developer-id, `teamID` SDSL569695, `signingStyle` automatic. Then check the exported `Loupe.app`:
   - `CFBundleShortVersionString` and `CFBundleVersion` match the bump, and the bundle ID is `com.smughead.Loupe` (not `.debug`).
   - `codesign -dv --verbose=2` shows `Authority=Developer ID Application` and team SDSL569695, and `codesign --verify --deep --strict` passes.
   - The bundled agent skill matches the repo: `diff -r "$APP/Contents/Resources/LoupeFeature_LoupeFeature.bundle/Contents/Resources/Skills" skills`.

4. **Build the disk image from the last one**, so it keeps its background, window layout and Applications shortcut:
   - `hdiutil convert ../release-<previous>/Loupe-v<previous>.dmg -format UDRW -o rw.dmg`, then `hdiutil resize -size 80m rw.dmg`.
   - Attach it with `-nobrowse -noautoopen -mountpoint`, replace `Loupe.app` with `ditto export/Loupe.app`, check its version and signature, and detach.
   - `hdiutil convert rw.dmg -format UDZO -imagekey zlib-level=9 -o Loupe-vX.Y.Z.dmg`, then delete `rw.dmg`.

5. **Sign the disk image itself.** `codesign --sign "<Developer ID Application identity for team SDSL569695>" --timestamp Loupe-vX.Y.Z.dmg` (find the identity with `security find-identity -v -p codesigning`). Don't skip this: Apple still notarizes an unsigned image, but Gatekeeper then rejects the image with "no usable signature". That happened during 2.3.0 and cost a second notarization.

6. **Notarize and staple.** `xcrun notarytool submit Loupe-vX.Y.Z.dmg --keychain-profile loupe-notary --wait > notarize.log 2>&1`. Run it in the background; it usually takes 2 to 5 minutes. The Mac has to be unlocked: while the screen is locked, `notarytool` can't read the saved sign-in and stops before uploading with "No Keychain password item found for profile: loupe-notary". Ask Brent to unlock the Mac, then retry; there's no need to set the profile up again. If it fails with "required agreement is missing", Brent has to accept Apple's updated developer agreement on developer.apple.com, then retry. Once accepted: `xcrun stapler staple` and `xcrun stapler validate`.

7. **Check what downloaders will see.** Both must say `source=Notarized Developer ID`:
   - The image: `spctl --assess --type open --context context:primary-signature --verbose=2 Loupe-vX.Y.Z.dmg`
   - The app inside it (mount read-only): `spctl --assess --type execute --verbose=2 <mount>/Loupe.app`

8. **Sign for the update feed and record the checksum.** `build/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update --account loupe Loupe-vX.Y.Z.dmg` (if that path is gone, `find` for `Sparkle/bin/sign_update` under `build/` or DerivedData). Save its `edSignature` and `length` to `sparkle-signature.txt`. Also note `shasum -a 256` and the time in UTC for the feed's `pubDate`. Re-sign if the image changes for any reason.

9. **Launch check, from the disk image and with the screen on.** Attach the image (`hdiutil attach "$R/Loupe-vX.Y.Z.dmg" -nobrowse -noautoopen`), then `open -n -g /Volumes/Loupe/Loupe.app`. Confirm with `pgrep -f /Volumes/Loupe/Loupe.app` that it stays running, that `lsappinfo info -app <pid>` shows the new build, and that its toolbar is visible (`CGWindowListCopyWindowInfo` shows its window at alpha 1 within a second). Quit it with `kill -TERM <pid>` and detach the image. Never quit Loupe by bundle ID or name: the `Loupe --mcp` processes from `/Applications/Loupe.app` serve connected agents. Two things went wrong here during 2.4.0:
   - Opened from `$R/export/`, which is inside Documents, Loupe made macOS ask for access to the Documents folder. Loupe doesn't need it, and the answer is saved for the installed Loupe too.
   - While the display was off, the toolbar stayed invisible, which looks like a broken build. `pmset -g log | grep "Display is turned" | tail -1` shows whether the display is on.

10. **Write the release notes** in `$R/release-notes.md`, following the last release's shape: a one-line summary ("Loupe X.Y ..."), then New, Changed and Fixed (only the sections that apply), the requirements and **Check for Updates…** line, and the image's SHA-256. This is customer-facing copy: no em dashes, describe what people can do rather than how it works, and have Brent read it before publishing.

11. **Add the feed entry.** Add a new `<item>` at the top of `docs/appcast.xml`, copying the last entry's shape: `title`, `pubDate`, `sparkle:version` (the build number), `sparkle:shortVersionString`, `sparkle:minimumSystemVersion` 14.0, the notes as HTML, and an `enclosure` pointing at `https://github.com/britchie4/Loupe/releases/download/vX.Y.Z/Loupe-vX.Y.Z.dmg` with the `edSignature` and `length` from step 8. Check it with `xmllint --noout docs/appcast.xml` and commit as "Add Loupe X.Y.Z to the update feed".

**Stop here.** Tell Brent what's ready, what you checked, and ask before publishing.

## Public half (only after Brent says to publish)

12. **Push and create the GitHub release.** Confirm the tag is unused (`git ls-remote --tags origin vX.Y.Z`), push the branch, then `gh release create vX.Y.Z "$R/Loupe-vX.Y.Z.dmg" --repo britchie4/Loupe --target release-X.Y.Z --title "Loupe vX.Y.Z" --notes-file "$R/release-notes.md" --latest`. The website and README link to `releases/latest`, so new downloads get it right away. Download it back from the release URL and compare its SHA-256 with the one you recorded.

13. **Open the release pull request** ("Release Loupe X.Y.Z") from `release-X.Y.Z` into `main`. Say what the feed entry points at and what was verified. Merging it is what reaches existing users, so merge only when Brent says to.

14. **After merging**, wait for the GitHub Pages build of the merge commit (`gh api repos/britchie4/Loupe/pages/builds/latest`) and confirm the live feed at `https://britchie4.github.io/Loupe/appcast.xml` lists the new version. That's the address installed copies use, and it forwards to `loupemac.app`, so follow redirects (`curl -fsSL`). Without `-L`, curl returns only the redirect page and it looks as if the update never went out. Then ask Brent to choose **Check for Updates…** in an older installed copy and confirm it updates and relaunches on the new version.
