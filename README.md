<p align="center"><img src="docs/icon.png" width="128" alt="Save Space icon"></p>

<h1 align="center">Save Space</h1>

A small Mac app that finds the gigabytes Xcode, simulators, Docker, package managers and JetBrains IDEs leave behind, and clears only the ones you pick.

![Save Space](docs/screenshot.png)

**It measures first and deletes only what you tick.** Everything is listed with its size, and nothing is ticked until you tick it. Items that could cost you something carry a warning.

## Why

I used to keep my Mac tidy with a few custom scripts and CleanMyMac. CleanMyMac does a great job on general clutter, but it didn't touch Docker, Apple's `container` tool, or the leftovers of older JetBrains IDE versions. Putting all the developer-specific cleanups in one app that measures everything first freed a whole new set of gigabytes on top of what I was already reclaiming.

## What it cleans

| Section | Item | Notes |
|---|---|---|
| Xcode | Derived data | Next build of each project is slower |
| | SwiftUI previews | |
| | Device support files (iOS, watchOS, tvOS, visionOS) | Copied again when you connect a device |
| | Xcode caches | |
| | Playground simulators | |
| | Archives older than 3 months | Contain dSYMs for crash reports of old releases |
| Simulators | Unavailable simulators | `xcrun simctl delete unavailable` |
| | Simulator caches | |
| | Simulator runtimes (each listed with its size) | Several GB each; Xcode can download them again |
| Package caches | Swift Package Manager, CocoaPods, Carthage, npm, Yarn | Only shown if present |
| | Homebrew | Old versions of installed packages and downloaded installers (`brew cleanup --prune=all`). The versions in use stay |
| Docker | Build cache, unused images | `docker builder prune -af`, `docker image prune -af` |
| | Stopped containers | Changes inside them are lost |
| | Unused volumes | May hold local databases |
| Apple containers | Build cache | `container builder delete --force`; starts the container services if needed and stops them again |
| | Unused images | `container image prune --all`; only measured while the container services are running |
| JetBrains | Older versions of installed IDEs | Settings, caches and logs of versions you upgraded from; the installed version's folders stay |
| | IDEs no longer installed | Their settings are lost; unticked by default |
| | Toolbox downloads and rollback copies | You can't roll back an IDE update afterwards |

Docker must be running to be measured and cleaned. Save Space only cleans the Docker engine on this Mac: if the active Docker context or `DOCKER_HOST` points to another machine, it lists nothing for Docker and tells you to switch back.

It never wipes all of `~/Library/Developer/CoreSimulator`, so your simulators and their data stay, and it keeps archives from the last 3 months.

## Install

### Build it yourself (recommended)

```bash
git clone https://github.com/s4cha/save-space.git
cd save-space
./build-app.sh
open "build/Save Space.app"
```

Builds with the Swift compiler from the Xcode Command Line Tools (`xcode-select --install`). No Xcode project involved. Drag the app into `/Applications` to keep it.

### Download a prebuilt copy

Grab the zip from [Releases](https://github.com/s4cha/save-space/releases), unzip it and move **Save Space.app** to `/Applications`.

The app is **ad hoc signed, not notarized**, so macOS blocks it the first time:

- **macOS 14:** right-click the app, choose **Open**, then **Open** again.
- **macOS 15 and later:** open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**.

### Permissions

Save Space needs **no Full Disk Access and no administrator password**. Everything it cleans lives in your own `~/Library` (Developer, Caches, Application Support), `~/.npm`, or is removed through the tools' own commands (`xcrun simctl`, `brew`, `docker`, `container`).

## Requirements

- macOS 14 or later (Apple silicon or Intel)
- To build: Xcode Command Line Tools
- Docker Desktop, Homebrew, Apple's `container` tool and JetBrains IDEs are optional: their sections only appear if they're installed

## Disclaimer

Provided as-is, without warranty. Deleting is permanent: review the list before clicking **Clean Up**.

## License

[MIT](LICENSE)
