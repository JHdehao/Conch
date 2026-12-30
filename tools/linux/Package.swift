// swift-tools-version:6.0
// Linux 上编 iOS 包用的 SwiftPM 外壳（tools/linux-build.sh 用；Mac / CI 仍走 Conch.xcodeproj）。
// Sources/ 下是指回仓库源码目录的软链，由 linux-build.sh 生成。依赖版本跟 Xcode 的 Package.resolved 一致。
import Foundation
import PackageDescription

let pkgDir = Context.packageDirectory
let repo = pkgDir + "/../../.."
let fw = repo + "/Frameworks"  // pkg 在 build/linux/pkg
// 可选组件：仓库里存在才编译/链接（公开库默认没有，源码里的 canImport / #if 守卫会自动关掉对应功能）
let hasKernarium = FileManager.default.fileExists(atPath: repo + "/vendor/kernarium/Loader/include")
let hasWDA = FileManager.default.fileExists(atPath: fw + "/ConchWDA.xcframework/ios-arm64/Headers/ConchWDA/module.modulemap")
let hasSculta = FileManager.default.fileExists(atPath: fw + "/Sculta/ios-arm64/libsculta_wasm.a")

let extraLibs: [String] = (hasWDA ? ["-L\(fw)/ConchWDA.xcframework/ios-arm64", "-lconch_wda"] : [])
    + (hasSculta ? ["-L\(fw)/Sculta/ios-arm64", "-lsculta_wasm"] : [])

var sdkFlags: [SwiftSetting] = [
    .swiftLanguageMode(.v5),
    .enableUpcomingFeature("BareSlashRegexLiterals"),  // Xcode 默认开（SWIFT_ENABLE_BARE_SLASH_REGEX），SwiftPM 默认关
    // @Query 用 Linux 版替身插件（Linux 工具链没有 SwiftDataMacros）
    .unsafeFlags(["-load-plugin-executable", pkgDir + "/../../../tools/linux/swiftdata-macros.py#SwiftDataMacros"]),
    .unsafeFlags(["-Xcc", "-fmodule-map-file=\(fw)/Tailscale.xcframework/ios-arm64/Headers/TailscaleC/module.modulemap",
                  "-F", "\(fw)/PDFium.xcframework/ios-arm64"]),
]
if hasKernarium {
    sdkFlags += [.unsafeFlags(["-Xcc", "-I" + pkgDir + "/Sources/KernariumLoader/headers",
                               "-Xcc", "-I" + pkgDir + "/Sources/KernariumLoader/headers/kernarium/darwin/include",
                               "-Xcc", "-I" + pkgDir + "/Sources/KernariumLoader/headers/kernarium/darwin/api/include"])]
}
if hasWDA {
    sdkFlags += [.unsafeFlags(["-Xcc", "-fmodule-map-file=\(fw)/ConchWDA.xcframework/ios-arm64/Headers/ConchWDA/module.modulemap"])]
}

var conchDeps: [Target.Dependency] = [
    "SwiftTerm", "Citadel",
    .product(name: "NIOCore", package: "swift-nio"),
    .product(name: "NIOPosix", package: "swift-nio"),
    .product(name: "NIOSSH", package: "swift-nio-ssh"),
    .product(name: "Crypto", package: "swift-crypto"),
]
if hasKernarium { conchDeps.insert("KernariumLoader", at: 0) }

// 链接时 clang 只拿到 --sysroot，读不到 SDKSettings，LC_BUILD_VERSION 的 sdk 会写成 18.0（系统按它决定新界面行为），
// 所以显式给 -isysroot（linux-build.sh 用 CONCH_IOS_SDK 传 SDK 路径）
let sdkLink: [String] = Context.environment["CONCH_IOS_SDK"].map { ["-Xclang-linker", "-isysroot", "-Xclang-linker", $0] } ?? []

let conchLinkFlags: [String] = sdkLink + [
    "-L\(fw)/Tailscale.xcframework/ios-arm64", "-ltailscale",
] + extraLibs + [
    "-F\(fw)/PDFium.xcframework/ios-arm64", "-framework", "PDFium",
    "-lresolv", "-framework", "Security", "-framework", "SystemConfiguration",
    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/Frameworks",
]
let widgetsLinkFlags: [String] = sdkLink + [
    "-Xlinker", "-application_extension",
    // 入口要是 Foundation 的 NSExtensionMain（同 Xcode），直接进 main 会崩在 _EXRunningExtension._shared
    "-Xlinker", "-e", "-Xlinker", "_NSExtensionMain",
    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/Frameworks",
    "-Xlinker", "-rpath", "-Xlinker", "@executable_path/../../Frameworks",
]

let kernariumTargets: [Target] = hasKernarium ? [
    .target(
        name: "KernariumLoader",
        path: "Sources/KernariumLoader",
        cxxSettings: [.unsafeFlags([
            "-std=c++20",
            "-I", pkgDir + "/Sources/KernariumLoader/headers",
            "-I", pkgDir + "/Sources/KernariumLoader/headers/kernarium/darwin/include",
            "-I", pkgDir + "/Sources/KernariumLoader/headers/kernarium/darwin/api/include",
        ])]
    ),
] : []

let conchTargets: [Target] = [
    .executableTarget(
        name: "Conch",
        dependencies: conchDeps,
        // Host.swift 用 Generated/ 里的 @Model 预展开版代替（expand-models.sh）；资源由 linux-build.sh 自己处理
        exclude: ["App/Models/Host.swift", "App/Assets.xcassets", "App/Localizable.xcstrings", "App/InfoPlist.xcstrings"],
        // 热重载只在 Debug：HOT_RELOAD 打开 HotReload.swift，-interposable 让 app 调自己的函数也经可改写的指针
        swiftSettings: sdkFlags + [.define("HOT_RELOAD", .when(configuration: .debug))],
        linkerSettings: [.unsafeFlags(["-Xlinker", "-interposable"], .when(configuration: .debug)), .unsafeFlags(conchLinkFlags)]
    ),
    .executableTarget(
        name: "ConchWidgets",
        exclude: ["App/Info.plist"],
        swiftSettings: [.swiftLanguageMode(.v5), .unsafeFlags(["-application-extension"])],
        linkerSettings: [.unsafeFlags(widgetsLinkFlags)]
    ),
]

let package = Package(
    name: "ConchLinux",
    platforms: [.iOS(.v18)],
    dependencies: [
        // SwiftTerm 的清单按「宿主」是 Linux 就排除 Apple/iOS 源码；linux-build.sh 检出同版本到 deps/ 并去掉这个判断
        .package(path: "deps/SwiftTerm"),
        .package(url: "https://github.com/orlandos-nl/Citadel", exact: "0.12.0"),
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.103.0"),
        .package(url: "https://github.com/Joannis/swift-nio-ssh.git", exact: "0.3.5"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
    ],
    targets: kernariumTargets + conchTargets
)
