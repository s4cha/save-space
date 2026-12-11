// Save Space — frees disk space taken by Xcode, simulators, package caches, Docker,
// Apple's container tool and JetBrains IDEs.
// The successor of claimSpace.sh: it measures first and deletes only what you tick.
// Build with ../build-app.sh (no Xcode project needed).

import SwiftUI
import AppKit

// MARK: - Model types

enum Phase { case idle, scanning, cleaning, done }

enum Category: String, CaseIterable, Identifiable {
    case xcode = "Xcode"
    case simulators = "Simulators"
    case packages = "Package caches"
    case docker = "Docker"
    case containers = "Apple containers"
    case jetbrains = "JetBrains"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .xcode: return "hammer.fill"
        case .simulators: return "iphone"
        case .packages: return "shippingbox.fill"
        case .docker: return "cube.fill"
        case .containers: return "square.stack.3d.up.fill"
        case .jetbrains: return "chevron.left.forwardslash.chevron.right"
        }
    }
}

enum Action {
    /// Delete everything inside these folders, keeping the folders themselves.
    case removeContents([URL])
    /// Delete these files or folders (optionally also their parent folders once empty).
    case removeItems([URL], pruneEmptyParents: Bool)
    /// Run a command-line tool.
    case command(String, [String])
}

struct Item: Identifiable {
    let id: String
    let category: Category
    let title: String
    let detail: String
    let action: Action
    var measure: [URL] = []      // folders whose size is the space this item frees
    var size: Int64? = nil
    var caution: String? = nil
    var preselect = true
    var reveal: URL? = nil
}

func fmt(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

// MARK: - Running tools

struct Output { let code: Int32; let stdout: String; let stderr: String }

enum Shell {
    /// GUI apps get a minimal PATH; Docker and its plugins live in these folders.
    static let path = "/usr/local/bin:/opt/homebrew/bin:\(NSHomeDirectory())/.docker/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    private final class Box { var data = Data() }

    static func run(_ exe: String, _ args: [String], timeout: Double? = nil) async -> Output {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                var env = ProcessInfo.processInfo.environment
                env["PATH"] = path
                p.environment = env
                let out = Pipe(), err = Pipe()
                p.standardOutput = out
                p.standardError = err
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch {
                    cont.resume(returning: Output(code: -1, stdout: "", stderr: "Could not start \(exe): \(error.localizedDescription)"))
                    return
                }
                if let t = timeout {
                    DispatchQueue.global().asyncAfter(deadline: .now() + t) { if p.isRunning { p.terminate() } }
                }
                let errBox = Box()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async { errBox.data = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                group.wait()
                p.waitUntilExit()
                cont.resume(returning: Output(code: p.terminationStatus,
                                              stdout: String(decoding: outData, as: UTF8.self),
                                              stderr: String(decoding: errBox.data, as: UTF8.self)))
            }
        }
    }

    /// Space used on disk, in bytes.
    static func diskUsage(_ urls: [URL]) async -> Int64 {
        let existing = urls.map(\.path).filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else { return 0 }
        let r = await run("/usr/bin/du", ["-skx"] + existing)
        return r.stdout.split(separator: "\n").reduce(Int64(0)) { sum, line in
            sum + (Int64(line.split(separator: "\t").first ?? "") ?? 0) * 1024
        }
    }
}

// MARK: - Finding what can go

struct SimDeviceList: Decodable { let devices: [String: [SimDevice]] }
struct SimDevice: Decodable { let udid: String; let name: String?; let isAvailable: Bool?; let dataPath: String? }

struct SimRuntime: Decodable {
    let identifier: String
    let version: String?
    let build: String?
    let platformIdentifier: String?
    let sizeBytes: Int64?
    let deletable: Bool?

    var platformName: String {
        let p = (platformIdentifier ?? "").lowercased()
        if p.contains("iphone") { return "iOS" }
        if p.contains("watch") { return "watchOS" }
        if p.contains("appletv") { return "tvOS" }
        if p.contains("xr") { return "visionOS" }
        return "Other"
    }
}

enum SpaceScanner {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static func lib(_ p: String) -> URL { home.appendingPathComponent("Library").appendingPathComponent(p) }

    static let dockerNotRunning = "Docker isn't running. Start Docker Desktop, then scan again."
    static let dockerCandidates = ["/usr/local/bin/docker", "/opt/homebrew/bin/docker",
                                   NSHomeDirectory() + "/.docker/bin/docker",
                                   "/Applications/Docker.app/Contents/Resources/bin/docker"]

    static func freeSpace() -> Int64? {
        let v = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage
    }

    static func scan(_ c: Category) async -> ([Item], String?) {
        switch c {
        case .xcode: return (await measured(xcode()), nil)
        case .simulators: return await simulators()
        case .packages:
            var items = packages()
            // With brew available, its own cleanup replaces the plain cache folder: it covers
            // the downloads too, plus old versions of installed packages.
            if let brew = await homebrew() {
                if let i = items.firstIndex(where: { $0.id == "homebrew" }) { items[i] = brew } else { items.append(brew) }
            }
            return (await measured(items), nil)
        case .docker: return await docker()
        case .containers: return await appleContainers()
        case .jetbrains: return await jetbrains()
        }
    }

    /// Fills in the size of every item that has folders to measure, in parallel.
    static func measured(_ items: [Item]) async -> [Item] {
        await withTaskGroup(of: (Int, Int64).self) { group in
            for (i, item) in items.enumerated() where item.size == nil {
                let urls = item.measure
                group.addTask { (i, await Shell.diskUsage(urls)) }
            }
            var out = items
            for await (i, size) in group { out[i].size = size }
            return out
        }
    }

    /// A cache folder whose contents can be emptied. nil if none of the folders exist.
    static func folder(_ id: String, _ c: Category, _ title: String, _ detail: String, _ urls: [URL],
                       caution: String? = nil, preselect: Bool = true) -> Item? {
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return nil }
        return Item(id: id, category: c, title: title, detail: detail, action: .removeContents(existing),
                    measure: existing, size: nil, caution: caution, preselect: preselect,
                    reveal: existing.count == 1 ? existing[0] : nil)
    }

    // Xcode

    static func xcode() -> [Item] {
        let dev = lib("Developer/Xcode")
        let supportDirs = ["iOS", "watchOS", "tvOS", "visionOS", "xrOS", "macOS"]
            .map { dev.appendingPathComponent("\($0) DeviceSupport") }
        var out = [
            folder("derived", .xcode, "Derived data",
                   "Build products and indexes. Xcode recreates them; each project's next build is slower.",
                   [dev.appendingPathComponent("DerivedData")]),
            folder("previews", .xcode, "SwiftUI previews",
                   "Preview builds and their simulators. Recreated when you open a preview.",
                   [dev.appendingPathComponent("UserData/Previews")]),
            folder("devicesupport", .xcode, "Device support files",
                   "Debug symbols copied from iPhones, Watches and other devices. Xcode copies them again the next time you connect a device (takes a few minutes).",
                   supportDirs),
            folder("xcodecaches", .xcode, "Xcode caches", "Temporary files Xcode recreates.",
                   [lib("Caches/com.apple.dt.Xcode")]),
            folder("playgrounds", .xcode, "Playground simulators", "Simulators used by Swift playgrounds.",
                   [lib("Developer/XCPGDevices")]),
        ].compactMap { $0 }

        let old = oldArchives(days: 90, in: dev.appendingPathComponent("Archives"))
        if !old.isEmpty {
            out.append(Item(id: "archives", category: .xcode,
                            title: "Archives older than 3 months (\(old.count))",
                            detail: "Builds you archived for distribution. Recent archives are kept.",
                            action: .removeItems(old, pruneEmptyParents: true), measure: old, size: nil,
                            caution: "Archives hold the dSYM files needed to read crash reports for those releases. Leave this unticked if those versions are still in use.",
                            preselect: false, reveal: dev.appendingPathComponent("Archives")))
        }
        return out
    }

    static func oldArchives(days: Int, in root: URL) -> [URL] {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        var out: [URL] = []
        for day in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for a in (try? fm.contentsOfDirectory(at: day, includingPropertiesForKeys: [.creationDateKey])) ?? []
            where a.pathExtension == "xcarchive" {
                let created = (try? a.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? Date()
                if created < cutoff { out.append(a) }
            }
        }
        return out
    }

    // Simulators

    static func simulators() async -> ([Item], String?) {
        let probe = await Shell.run("/usr/bin/xcrun", ["--find", "simctl"], timeout: 30)
        guard probe.code == 0 else { return ([], "Xcode isn't installed, so there are no simulators to clean.") }
        var out: [Item] = []

        let list = await Shell.run("/usr/bin/xcrun", ["simctl", "list", "devices", "-j"], timeout: 60)
        if let decoded = try? JSONDecoder().decode(SimDeviceList.self, from: Data(list.stdout.utf8)) {
            let dead = decoded.devices.values.flatMap { $0 }.filter { $0.isAvailable == false }
            if !dead.isEmpty {
                let dirs = dead.compactMap(\.dataPath).map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
                out.append(Item(id: "deadsims", category: .simulators,
                                title: "Unavailable simulators (\(dead.count))",
                                detail: "Simulators for OS versions that are no longer installed. They can't be used anymore.",
                                action: .command("/usr/bin/xcrun", ["simctl", "delete", "unavailable"]),
                                measure: dirs))
            }
        }
        if let caches = folder("simcaches", .simulators, "Simulator caches",
                               "Recreated when a simulator starts (its first launch is slower).",
                               [lib("Developer/CoreSimulator/Caches")]) {
            out.append(caches)
        }
        out = await measured(out)

        // Simulator runtimes: several GB each. Nothing is preselected; older ones are labelled.
        let rt = await Shell.run("/usr/bin/xcrun", ["simctl", "runtime", "list", "-j"], timeout: 60)
        if let decoded = try? JSONDecoder().decode([String: SimRuntime].self, from: Data(rt.stdout.utf8)) {
            let byPlatform = Dictionary(grouping: decoded.values.filter { $0.deletable != false }, by: \.platformName)
            for platform in byPlatform.keys.sorted() {
                let sorted = byPlatform[platform]!.sorted {
                    ($0.version ?? "").compare($1.version ?? "", options: .numeric) == .orderedDescending
                }
                for (i, r) in sorted.enumerated() {
                    let name = "\(platform) \(r.version ?? "?")" + (r.build.map { " (\($0))" } ?? "")
                    out.append(Item(id: "runtime-\(r.identifier)", category: .simulators,
                                    title: "\(name) runtime",
                                    detail: i == 0 ? "Your newest \(platform) simulator runtime."
                                                   : "An older \(platform) simulator runtime. Xcode can download it again (Settings → Components).",
                                    action: .command("/usr/bin/xcrun", ["simctl", "runtime", "delete", r.identifier]),
                                    measure: [], size: r.sizeBytes ?? 0, caution: nil, preselect: false, reveal: nil))
                }
            }
        }
        return (out, nil)
    }

    // Package managers

    static func packages() -> [Item] {
        [
            folder("swiftpm", .packages, "Swift Package Manager", "Downloaded packages. Fetched again when a project needs them.",
                   [lib("Caches/org.swift.swiftpm")]),
            folder("cocoapods", .packages, "CocoaPods", "Downloaded pods. Fetched again on the next pod install.",
                   [lib("Caches/CocoaPods")]),
            folder("carthage", .packages, "Carthage", "Downloaded frameworks. Fetched again when needed.",
                   [lib("Caches/org.carthage.CarthageKit")]),
            folder("homebrew", .packages, "Homebrew", "Downloaded installers of things already installed.",
                   [lib("Caches/Homebrew")]),
            folder("npm", .packages, "npm", "Downloaded packages. Fetched again on the next npm install.",
                   [home.appendingPathComponent(".npm/_cacache")]),
            folder("yarn", .packages, "Yarn", "Downloaded packages. Fetched again on the next yarn install.",
                   [lib("Caches/Yarn")]),
        ].compactMap { $0 }
    }

    static let brewCandidates = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]

    /// Old versions of installed packages and downloaded installers, sized by brew's own dry run.
    /// nil if brew isn't installed or the dry run fails, so the plain cache folder is used instead.
    static func homebrew() async -> Item? {
        guard let brew = brewCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let r = await Shell.run(brew, ["cleanup", "--prune=all", "-n"], timeout: 180)
        guard r.code == 0 else { return nil }
        // "==> This operation would free approximately 2.2GB of disk space."
        var size: Int64 = 0
        if let range = r.stdout.range(of: "free approximately ") {
            size = parseDockerSize(String(r.stdout[range.upperBound...]))
        }
        return Item(id: "homebrew", category: .packages, title: "Homebrew",
                    detail: "Older versions of installed packages, and downloaded installers. The versions you use now stay.",
                    action: .command(brew, ["cleanup", "--prune=all"]), measure: [], size: size)
    }

    // Docker

    static func docker() async -> ([Item], String?) {
        guard let docker = dockerCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return ([], "Docker isn't installed.")
        }
        // Only clean the Docker engine on this Mac. A context or DOCKER_HOST can point the CLI at a
        // remote server, where pruning containers and volumes would delete real data.
        let target: [String]
        switch await localDockerTarget(docker) {
        case .local(let args): target = args
        case .remote(let endpoint):
            return ([], "Docker is pointed at another machine (\(endpoint)). Save Space only cleans Docker on this Mac. Switch with docker context use desktop-linux, then scan again.")
        case .unknown:
            return ([], dockerNotRunning)
        }

        let r = await Shell.run(docker, target + ["system", "df", "--format", "{{json .}}"], timeout: 60)
        guard r.code == 0 else { return ([], dockerNotRunning) }

        var reclaim: [String: Int64] = [:]
        for line in r.stdout.split(separator: "\n") {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let type = obj["Type"] as? String else { continue }
            reclaim[type] = parseDockerSize(obj["Reclaimable"] as? String ?? "")
        }
        // Listed in the order they're cleaned: containers first frees more images.
        let out = [
            Item(id: "docker-containers", category: .docker, title: "Stopped containers",
                 detail: "Containers that aren't running.",
                 action: .command(docker, target + ["container", "prune", "-f"]), measure: [], size: reclaim["Containers"] ?? 0,
                 caution: "Changes made inside a stopped container are lost. Containers from docker compose are recreated by docker compose up.",
                 preselect: false, reveal: nil),
            Item(id: "docker-images", category: .docker, title: "Unused images",
                 detail: "Images no container uses, running or stopped. Downloaded or rebuilt again when needed.",
                 action: .command(docker, target + ["image", "prune", "-af"]), measure: [], size: reclaim["Images"] ?? 0),
            Item(id: "docker-build", category: .docker, title: "Build cache",
                 detail: "Layers kept to speed up docker build. The next builds are slower.",
                 action: .command(docker, target + ["builder", "prune", "-af"]), measure: [], size: reclaim["Build Cache"] ?? 0),
            Item(id: "docker-volumes", category: .docker, title: "Unused volumes",
                 detail: "Volumes no container uses.",
                 action: .command(docker, target + ["volume", "prune", "-af"]), measure: [], size: reclaim["Local Volumes"] ?? 0,
                 caution: "Volumes hold data such as local databases, including ones from projects that are only stopped. Tick this only if you don't need that data.",
                 preselect: false, reveal: nil),
        ]
        return (out, nil)
    }

    enum DockerTarget { case local([String]), remote(String), unknown }

    /// Works out which engine the docker CLI would talk to and returns the arguments that pin it,
    /// so switching context between scan and clean-up can't redirect the prunes elsewhere.
    static func localDockerTarget(_ docker: String) async -> DockerTarget {
        if let host = ProcessInfo.processInfo.environment["DOCKER_HOST"], !host.isEmpty {
            return host.hasPrefix("unix://") ? .local([]) : .remote(host)
        }
        let name = await Shell.run(docker, ["context", "show"], timeout: 20)
        let context = name.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.code == 0, !context.isEmpty else { return .unknown }
        let inspect = await Shell.run(docker, ["context", "inspect", context, "--format", "{{.Endpoints.docker.Host}}"], timeout: 20)
        let endpoint = inspect.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard inspect.code == 0, !endpoint.isEmpty else { return .unknown }
        return endpoint.hasPrefix("unix://") ? .local(["--context", context]) : .remote(endpoint)
    }

    // Apple containers (the `container` CLI)

    static let containerCandidates = ["/usr/local/bin/container", "/opt/homebrew/bin/container"]

    /// Runs a `container` command, starting the container services first if they're off
    /// and stopping them again afterwards, so the Mac is left as it was.
    static func withContainerServices(_ container: String, _ args: [String]) -> Action {
        let script = """
        c="$1"; shift
        started=0
        if ! "$c" system status >/dev/null 2>&1; then
          "$c" system start --disable-kernel-install --timeout 60 || exit 1
          started=1
        fi
        "$c" "$@"; rc=$?
        [ "$started" = 1 ] && "$c" system stop
        exit $rc
        """
        return .command("/bin/sh", ["-c", script, "sh", container] + args)
    }

    static func appleContainers() async -> ([Item], String?) {
        guard let container = containerCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return ([], "Apple's container tool isn't installed.")
        }
        var out: [Item] = []
        // The builder is a container whose disk holds the build cache. Measured on disk, so it
        // shows even when the container services are off.
        let buildkit = lib("Application Support/com.apple.container/containers/buildkit")
        if FileManager.default.fileExists(atPath: buildkit.path) {
            out.append(Item(id: "container-builder", category: .containers, title: "Build cache",
                            detail: "The builder used by container build, with its cache. Recreated by the next build, which is slower.",
                            action: withContainerServices(container, ["builder", "delete", "--force"]),
                            measure: [buildkit]))
        }
        out = await measured(out)

        let status = await Shell.run(container, ["system", "status"], timeout: 20)
        guard status.code == 0 else {
            return (out, "The container services are off, so unused images can't be measured. Run container system start, then scan again.")
        }
        let df = await Shell.run(container, ["system", "df", "--format", "json"], timeout: 60)
        if let obj = try? JSONSerialization.jsonObject(with: Data(df.stdout.utf8)) as? [String: Any],
           let images = obj["images"] as? [String: Any],
           let reclaim = (images["reclaimable"] as? NSNumber)?.int64Value {
            out.append(Item(id: "container-images", category: .containers, title: "Unused images",
                            detail: "Images no container uses. Downloaded or rebuilt again when needed.",
                            action: withContainerServices(container, ["image", "prune", "--all"]),
                            measure: [], size: reclaim))
        }
        return (out, nil)
    }

    // JetBrains IDEs

    /// Folders where each IDE version keeps its own folder, named like "PyCharm2026.3".
    static let jetbrainsRoots = ["Application Support/JetBrains", "Caches/JetBrains", "Logs/JetBrains"].map { lib($0) }

    /// Splits "PyCharm2026.3" into ("PyCharm", "2026.3"). nil for other folders (Toolbox, Daemon…).
    static func splitVersioned(_ name: String) -> (product: String, version: String)? {
        guard let i = name.firstIndex(where: \.isNumber), i != name.startIndex else { return nil }
        let product = String(name[..<i]), version = String(name[i...])
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 4,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }),
              product.allSatisfy(\.isLetter) else { return nil }
        return (product, version)
    }

    /// The folder names ("PyCharm2026.3") used by the JetBrains IDEs installed on this Mac.
    static func installedJetBrainsDirs() async -> Set<String> {
        let fm = FileManager.default
        var apps: Set<String> = []
        let found = await Shell.run("/usr/bin/mdfind", ["kMDItemCFBundleIdentifier == 'com.jetbrains.*'"], timeout: 30)
        apps.formUnion(found.stdout.split(separator: "\n").map(String.init))
        for dir in ["/Applications", home.appendingPathComponent("Applications").path,
                    home.appendingPathComponent("Applications/JetBrains Toolbox").path] {
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where name.hasSuffix(".app") {
                apps.insert(dir + "/" + name)
            }
        }
        var out: Set<String> = []
        for app in apps where !app.hasPrefix(lib("").path) {
            let info = URL(fileURLWithPath: app).appendingPathComponent("Contents/Resources/product-info.json")
            guard let data = try? Data(contentsOf: info),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let dir = obj["dataDirectoryName"] as? String else { continue }
            out.insert(dir)
        }
        return out
    }

    static func jetbrains() async -> ([Item], String?) {
        let fm = FileManager.default
        // product → version → folders (settings, caches, logs)
        var found: [String: [String: [URL]]] = [:]
        for root in jetbrainsRoots {
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
                guard let (product, version) = splitVersioned(name) else { continue }
                found[product, default: [:]][version, default: []].append(root.appendingPathComponent(name))
            }
        }
        let toolboxCache = lib("Caches/JetBrains/Toolbox")
        let toolbox = [
            folder("toolbox-download", .jetbrains, "Toolbox downloads",
                   "Installers Toolbox downloaded for IDEs that are already installed.",
                   [toolboxCache.appendingPathComponent("download")]),
            folder("toolbox-backup", .jetbrains, "Toolbox rollback copies",
                   "Copies of the previous version of each IDE, kept so Toolbox can roll back an update. You can't roll back after deleting them.",
                   [toolboxCache.appendingPathComponent("backup")]),
        ].compactMap { $0 }
        if found.isEmpty && toolbox.isEmpty { return ([], "No JetBrains IDEs found.") }

        let installed = await installedJetBrainsDirs()
        let newestFirst: (String, String) -> Bool = { $0.compare($1, options: .numeric) == .orderedDescending }
        var out: [Item] = []
        for product in found.keys.sorted() {
            let versions = found[product]!
            let inUse = versions.keys.filter { installed.contains(product + $0) }
            if let current = inUse.sorted(by: newestFirst).first {
                // Keep every installed version and anything newer (an EAP, say).
                let old = versions.keys.filter { !inUse.contains($0) && newestFirst(current, $0) }.sorted(by: newestFirst)
                guard !old.isEmpty else { continue }
                let urls = old.flatMap { versions[$0]! }
                out.append(Item(id: "jb-old-\(product)", category: .jetbrains,
                                title: "\(product): older versions (\(old.joined(separator: ", ")))",
                                detail: "Settings, caches and logs of versions you've upgraded from. \(product) \(current) has its own copy and keeps it.",
                                action: .removeItems(urls, pruneEmptyParents: false), measure: urls))
            } else {
                let all = versions.keys.sorted(by: newestFirst)
                let urls = all.flatMap { versions[$0]! }
                out.append(Item(id: "jb-gone-\(product)", category: .jetbrains,
                                title: "\(product): not installed (\(all.joined(separator: ", ")))",
                                detail: "Settings, caches and logs left behind by an IDE that isn't on this Mac anymore.",
                                action: .removeItems(urls, pruneEmptyParents: false), measure: urls,
                                caution: "Its settings are lost: if you install \(product) again it starts from defaults. Leave this unticked if you run it from somewhere Save Space can't see, such as an external drive.",
                                preselect: false, reveal: nil))
            }
        }
        return (await measured(out + toolbox), nil)
    }

    /// Docker prints decimal sizes like "1.234GB (45%)" or "512kB".
    static func parseDockerSize(_ s: String) -> Int64 {
        let token = s.split(separator: " ").first.map(String.init) ?? ""
        let number = token.prefix { "0123456789.".contains($0) }
        let unit = token.dropFirst(number.count).uppercased()
        let mult: Double = ["B": 1, "KB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12][unit] ?? 1
        return Int64((Double(number) ?? 0) * mult)
    }
}

// MARK: - Deleting

enum Cleaner {
    static func perform(_ action: Action) async -> (ok: Bool, log: String) {
        let fm = FileManager.default
        switch action {
        case .removeContents(let dirs):
            let children = dirs.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil)) ?? [] }
            return await remove(children)
        case .removeItems(let urls, let prune):
            let r = await remove(urls)
            if prune {
                for parent in Set(urls.map { $0.deletingLastPathComponent() }) {
                    let left = ((try? fm.contentsOfDirectory(atPath: parent.path)) ?? ["?"]).filter { $0 != ".DS_Store" }
                    if left.isEmpty { try? fm.removeItem(at: parent) }
                }
            }
            return r
        case .command(let exe, let args):
            let r = await Shell.run(exe, args, timeout: 900)
            let text = [r.stdout, r.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
            return (r.code == 0, text)
        }
    }

    static func remove(_ urls: [URL]) async -> (ok: Bool, log: String) {
        let fm = FileManager.default
        var ok = true, log = ""
        for u in urls where fm.fileExists(atPath: u.path) {
            if (try? fm.removeItem(at: u)) != nil { continue }
            // Some caches contain read-only folders: make them writable and try again.
            _ = await Shell.run("/bin/chmod", ["-R", "u+w", u.path])
            do { try fm.removeItem(at: u) } catch {
                ok = false
                log += "Couldn't delete \(u.path): \(error.localizedDescription)\n"
            }
        }
        return (ok, log)
    }
}

// MARK: - View model

@MainActor
final class SpaceModel: ObservableObject {
    @Published var phase: Phase = .idle
    @Published var items: [Item] = []
    @Published var selected: Set<String> = []
    @Published var pending: Set<Category> = []
    @Published var notes: [Category: String] = [:]
    @Published var banner: (text: String, good: Bool)? = nil
    @Published var log = ""
    @Published var freeSpace: Int64? = nil
    // UI state (kept here: @State needs a compiler plugin that ships only with full Xcode)
    @Published var confirmClean = false
    @Published var showDetails = false

    var busy: Bool { phase == .scanning || phase == .cleaning }
    var selectedItems: [Item] { items.filter { selected.contains($0.id) } }
    var selectedTotal: Int64 { selectedItems.reduce(0) { $0 + ($1.size ?? 0) } }
    var total: Int64 { items.reduce(0) { $0 + ($1.size ?? 0) } }
    func rows(in c: Category) -> [Item] { items.filter { $0.category == c } }
    func size(of c: Category) -> Int64 { rows(in: c).reduce(0) { $0 + ($1.size ?? 0) } }
    var dockerStopped: Bool { notes[.docker] == SpaceScanner.dockerNotRunning }

    var statusText: String {
        let free = freeSpace.map { " · \(fmt($0)) free on this Mac" } ?? ""
        switch phase {
        case .idle, .scanning: return "Measuring…" + free
        case .cleaning: return "Deleting selected items…"
        case .done: return (total == 0 ? "Nothing to clean up" : "\(fmt(total)) can be freed") + free
        }
    }

    func scan(keepBanner: Bool = false) {
        guard !busy else { return }
        phase = .scanning
        if !keepBanner { banner = nil }
        items = []; selected = []; notes = [:]
        freeSpace = SpaceScanner.freeSpace()
        pending = Set(Category.allCases)
        for c in Category.allCases {
            Task {
                let (found, note) = await SpaceScanner.scan(c)
                let shown = found.filter { ($0.size ?? 0) > 0 }
                items.append(contentsOf: shown)
                notes[c] = note
                pending.remove(c)
                if pending.isEmpty {
                    phase = .done
                    freeSpace = SpaceScanner.freeSpace()
                }
            }
        }
    }

    var confirmTitle: String {
        "Delete \(selectedItems.count) item(s), about \(fmt(selectedTotal))?"
    }

    var confirmMessage: String {
        var s = "This can't be undone."
        let devSelected = selectedItems.contains { $0.category == .xcode || $0.category == .simulators }
        let running = Self.runningDevApps()
        if devSelected && !running.isEmpty {
            s += " Quit \(running.joined(separator: " and ")) first, so they don't hold on to files being deleted."
        }
        let toolboxSelected = selectedItems.contains { $0.id.hasPrefix("toolbox-") }
        let toolboxRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.jetbrains.toolbox").isEmpty
        if toolboxSelected && toolboxRunning {
            s += " Quit JetBrains Toolbox first, so it doesn't use the downloads being deleted."
        }
        if selectedItems.contains(where: { $0.caution != nil }) {
            s += " Some selected items have a warning: check them before continuing."
        }
        return s
    }

    static func runningDevApps() -> [String] {
        [("com.apple.dt.Xcode", "Xcode"), ("com.apple.iphonesimulator", "Simulator")]
            .filter { !NSRunningApplication.runningApplications(withBundleIdentifier: $0.0).isEmpty }
            .map { $0.1 }
    }

    func clean() {
        let chosen = selectedItems
        guard !busy, !chosen.isEmpty else { return }
        phase = .cleaning
        banner = nil
        let estimate = chosen.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
        Task {
            var failed: [String] = []
            for item in chosen {
                log += "▶ \(item.title)\n"
                let r = await Cleaner.perform(item.action)
                if !r.log.isEmpty { log += r.log + "\n" }
                if !r.ok { failed.append(item.title) }
            }
            phase = .done
            if failed.isEmpty {
                banner = ("Freed about \(fmt(estimate)).", true)
            } else {
                banner = ("Some items weren't fully deleted: \(failed.joined(separator: ", ")). Open Details to see why.", false)
                showDetails = true
            }
            scan(keepBanner: true)
        }
    }

    func openDocker() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Docker.app"))
    }
}

// MARK: - Views

struct ContentView: View {
    @EnvironmentObject var model: SpaceModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let b = model.banner { bannerView(b) }
            list
            Divider()
            footer
        }
        .frame(minWidth: 640, minHeight: 600)
        .onAppear { model.scan() }
        .confirmationDialog(model.confirmTitle, isPresented: $model.confirmClean, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { model.clean() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.confirmMessage)
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: 30, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text("Save Space").font(.title2.bold())
                Text(model.statusText).foregroundStyle(.secondary)
            }
            Spacer()
            Button { model.scan() } label: { Label("Scan Again", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.busy)
        }
        .padding(16)
    }

    private func bannerView(_ b: (text: String, good: Bool)) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: b.good ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(b.good ? Color.green : Color.orange)
            Text(b.text)
            Spacer()
            Button { model.banner = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background((b.good ? Color.green : Color.orange).opacity(0.12))
    }

    private var list: some View {
        List {
            ForEach(Category.allCases) { c in
                Section {
                    let rows = model.rows(in: c)
                    if rows.isEmpty {
                        if model.pending.contains(c) {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("Measuring…").foregroundStyle(.secondary)
                            }
                        } else {
                            HStack {
                                Text(model.notes[c] ?? "Nothing to clean.").foregroundStyle(.secondary)
                                Spacer()
                                if c == .docker && model.dockerStopped
                                    && FileManager.default.fileExists(atPath: "/Applications/Docker.app") {
                                    Button("Open Docker Desktop") { model.openDocker() }
                                }
                            }
                        }
                    } else {
                        ForEach(rows) { ItemRow(item: $0) }
                        if let note = model.notes[c] {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                        if c == .docker {
                            Text("Docker keeps everything in one disk image. macOS sees the freed space a few moments after cleaning.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    HStack {
                        Label(c.rawValue, systemImage: c.symbol)
                        Spacer()
                        if model.pending.contains(c) {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(fmt(model.size(of: c))).monospacedDigit()
                        }
                    }
                }
            }
            if !model.log.isEmpty {
                Section {
                    DisclosureGroup("Details", isExpanded: $model.showDetails) {
                        ScrollView {
                            Text(model.log)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(minHeight: 120, maxHeight: 240)
                    }
                }
            }
        }
        .listStyle(.inset)
    }

    private var footer: some View {
        HStack {
            Text(model.selectedItems.isEmpty ? "Nothing selected"
                 : "\(model.selectedItems.count) selected · \(fmt(model.selectedTotal))")
                .foregroundStyle(.secondary)
            Spacer()
            if model.busy { ProgressView().controlSize(.small) }
            Button("Clean Up…") { model.confirmClean = true }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(model.selectedItems.isEmpty || model.busy)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}

struct ItemRow: View {
    @EnvironmentObject var model: SpaceModel
    let item: Item

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Toggle("", isOn: Binding(
                get: { model.selected.contains(item.id) },
                set: { on in if on { model.selected.insert(item.id) } else { model.selected.remove(item.id) } }
            ))
            .labelsHidden()
            .toggleStyle(.checkbox)
            .disabled(model.busy)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.title)
                Text(item.detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let caution = item.caution {
                    Label(caution, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            Text(fmt(item.size ?? 0)).monospacedDigit().foregroundStyle(.secondary)
            if let url = item.reveal {
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: {
                    Image(systemName: "arrow.right.circle")
                }
                .buttonStyle(.borderless)
                .help("Show in Finder")
            }
        }
        .padding(.vertical, 3)
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct SaveSpaceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var model = SpaceModel()

    var body: some Scene {
        Window("Save Space", id: "main") {
            ContentView().environmentObject(model)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
