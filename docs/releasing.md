# Releasing Afterglow

`./build-app.sh` makes `dist/Afterglow.app` from the `[app]` tables of [saanru.toml](../saanru.toml). Without arguments it signs ad hoc, which needs no certificate. That app starts on the Mac that built it. A Mac that downloads it blocks it until `xattr -d com.apple.quarantine Afterglow.app`. For others, sign and notarize it.

The version comes from `[package]` in saanru.toml. Raise it before a release.

## On your Mac

You need a membership in the Apple Developer Program and a **Developer ID Application** certificate with its private key in the login keychain. Xcode creates one under Settings → Accounts → Manage Certificates. This lists what you have:

```sh
security find-identity -v -p codesigning
```

Store the credentials for the notary service once. The command asks for an [app-specific password](https://support.apple.com/102654).

```sh
xcrun notarytool store-credentials afterglow-notary --apple-id you@example.com --team-id TEAMID
```

Then build:

```sh
./build-app.sh --universal --sign "Developer ID Application: Your Name (TEAMID)" --notarize afterglow-notary
```

The script signs with the hardened runtime, sends the app to Apple, waits for the answer and staples the ticket to the app. If a step fails, the previous app stays in `dist`. Check the result and pack it with `ditto`, which keeps the signature intact:

```sh
xcrun stapler validate dist/Afterglow.app
spctl --assess --type execute --verbose dist/Afterglow.app
ditto -c -k --keepParent dist/Afterglow.app dist/Afterglow.zip
```

If Apple refuses the app, `xcrun notarytool log ID --keychain-profile afterglow-notary` says why.

## Entitlements

Afterglow has none. The hardened runtime restricts the memory, libraries and debugging of the app's own process, and access to things such as the microphone. [Apple's list](https://developer.apple.com/documentation/security/hardened-runtime) has no restriction on starting another program, so FFmpeg and ffprobe run without an entitlement. They are separate processes, so their libraries do not have to pass the app's library validation either.

## In GitHub Actions

[CI](../.github/workflows/ci.yml) checks the source, tests each module in its own job and keeps an ad-hoc signed universal app as an artifact.

[Release build](../.github/workflows/release.yml) is started by hand. It signs and notarizes the app and keeps the zip as an artifact of the run. It does not create a tag or a GitHub release. Create an environment named `release` in the repository settings, limit it to the `main` branch, require a reviewer, and give it these secrets:

| Secret | Value |
|---|---|
| `MACOS_CERTIFICATE_P12` | the certificate and its private key, exported from Keychain Access as `.p12`, in base64 |
| `MACOS_CERTIFICATE_PASSWORD` | the password of that export |
| `NOTARY_KEY_P8` | an App Store Connect **team** API key (`.p8`) with the Developer role, in base64 |
| `NOTARY_KEY_ID` | the ID of that key |
| `NOTARY_ISSUER_ID` | the issuer ID shown above the list of keys |

`base64 -i FILE | pbcopy` copies a file in base64. The workflow puts both credentials into a keychain that it deletes after the build.

Both workflows install the Saanru release named in [setup-saanru](../.github/actions/setup-saanru/action.yml) and compare its SHA-256. To move to another release, change the version and the sum there. Actions are pinned by commit.

Before the first run, create the GitHub environment `release`, restrict it to `main` and require a reviewer. GitHub creates a missing environment without any protection.
