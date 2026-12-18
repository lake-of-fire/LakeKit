// swift-tools-version: 6.2
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "LakeKit",
    platforms: [.macOS("15.0"), .iOS(.v15)],
    products: [
        // Products define the executables and libraries a package produces, and make them visible to other packages.
        .library(
            name: "LakeKit",
//            type: .static,
            targets: ["LakeKit"]),
    ],
    dependencies: [
//        .package(url: "https://github.com/lake-of-fire/RealmBinary.git", branch: "main"),
        // BigSyncKit uses the application fork for the same Realm identity.
        // Keep direct and transitive package references on one repository and revision.
        .package(
            url: "https://github.com/aehlke/realm-swift.git",
            revision: "31e0a0a3064f10497a9a504bcb357873c4c66b4d"
        ),
        .package(path: "../BigSyncKit"),
        .package(path: "../RealmSwiftGaps"),
        .package(path: "../SwiftUIDownloads"),
        .package(path: "../SwiftUtilities"),
        .package(url: "https://github.com/lake-of-fire/LakeImage.git", branch: "main"),
//        .package(url: "https://github.com/NuPlay/ExpandableText.git", branch: "main"),
        .package(path: "../swiftui-webview"),
//        .package(url: "https://github.com/demharusnam/SwiftUIDrag.git", branch: "main"),
        .package(url: "https://github.com/apple/swift-collections.git", branch: "main"),
        .package(url: "https://github.com/lake-of-fire/BetterSafariView2.git", branch: "main"),
        .package(url: "https://github.com/lake-of-fire/keychain-swift.git", branch: "master"),
        .package(url: "https://github.com/lake-of-fire/DSFSearchField.git", branch: "main"),
//        .package(url: "https://github.com/twostraws/Inferno.git", branch: "main"),
//        .package(url: "https://github.com/elai950/AlertToast.git", branch: "master"),
//        .package(url: "https://github.com/exyte/Grid.git", branch: "master"),
//        .package(url: "https://github.com/JiHoonAHN/XcodeSnippet.git", branch: "main"),
        .package(url: "https://github.com/lake-of-fire/StoreHelper.git", branch: "main"),
//        .package(url: "https://github.com/ryanlintott/FrameUp.git", branch: "main"),
//        .package(url: "https://github.com/tevelee/SwiftUI-Flow.git", branch: "main"),
//        .package(path: "../SwiftUI-Flow"),
//        .package(url: "https://github.com/danielsaidi/SwiftUIKit.git", branch: "master"),
        .package(url: "https://github.com/lake-of-fire/FilePicker.git", branch: "main"),
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", branch: "development"),
//        .package(url: "https://github.com/kean/Pulse.git", branch: "main"),
        .package(url: "https://github.com/stevengharris/SplitView.git", branch: "main"),
        .package(url: "https://github.com/lake-of-fire/VisionLiveText_SwiftUICompatible.git", branch: "main"),
        .package(url: "https://github.com/EmergeTools/Pow.git", branch: "main"),
        .package(url: "https://github.com/apple/swift-log.git", branch: "main"),
        .package(url: "https://github.com/siteline/swiftui-introspect.git", from: "26.0.0"),
        .package(url: "https://github.com/Tunous/DebouncedOnChange.git", branch: "main"),
        .package(url: "https://github.com/lake-of-fire/Puppy.git", branch: "main"),
        .package(url: "https://github.com/lake-of-fire/CloudKitSyncMonitor.git", branch: "main"),
        .package(url: "https://github.com/johnpatrickmorgan/NavigationBackport.git", branch: "main"),
        .package(url: "https://github.com/lake-of-fire/PersistedLRUCache.git", revision: "fc486ae9e566106de8c4a319b012117055791525"),
        //        .package(path: "../FramedScreenshotsTool"),
    ],
    targets: [
        // Targets are the basic building blocks of a package. A target can define a module or a test suite.
        // Targets can depend on other targets in this package, and on products in packages this package depends on.
        .target(
            name: "LakeKit",
            dependencies: [
                .product(name: "SwiftUIWebView", package: "swiftui-webview"),
//                .product(name: "RealmSwift", package: "RealmBinary"),
                .product(name: "RealmSwift", package: "realm-swift"),
                .product(name: "RealmSwiftGaps", package: "RealmSwiftGaps"),
                .product(name: "OrderedCollections", package: "swift-collections"),
                .product(name: "DebouncedOnChange", package: "DebouncedOnChange"),
                .product(name: "BetterSafariView", package: "BetterSafariView2"),
                .product(name: "KeychainSwift", package: "keychain-swift"),
                .product(name: "ZIPFoundation", package: "ZipFoundation"),
                .product(name: "DSFSearchField", package: "DSFSearchField", condition: .when(platforms: [.macOS])),
                .product(name: "BigSyncKit", package: "BigSyncKit"),
//                .product(name: "ExyteGrid", package: "Grid"),
//                .product(name: "XcodeSnippet", package: "XcodeSnippet"),
                .product(name: "StoreHelper", package: "StoreHelper"),
//                .product(name: "FrameUp", package: "FrameUp"),
//                .product(name: "Flow", package: "SwiftUI-Flow"),
                //                .product(name: "SwiftUIKit", package: "SwiftUIKit"),
                .product(
                    name: "VisionLiveText_SwiftUICompatible",
                    package: "VisionLiveText_SwiftUICompatible",
                    condition: .when(platforms: [.iOS])
                ),
                .product(name: "FilePicker", package: "FilePicker"),
                .product(name: "SwiftUIDownloads", package: "SwiftUIDownloads"),
//                .product(name: "Pulse", package: "Pulse"),
//                .product(name: "PulseUI", package: "Pulse"),
                .product(name: "SwiftUtilities", package: "SwiftUtilities"),
                .product(name: "SwiftUIIntrospect", package: "swiftui-introspect"),
                .product(name: "SplitView", package: "SplitView"),
                .product(name: "LakeImage", package: "LakeImage"),
                .product(name: "Logging", package: "swift-log"),
                .product(name: "Puppy", package: "Puppy"),
                .product(name: "Pow", package: "Pow"),
//                .product(name: "Inferno", package: "Inferno"),
                .product(name: "CloudKitSyncMonitor", package: "CloudKitSyncMonitor"),
                .product(name: "NavigationBackport", package: "NavigationBackport"),
                .product(
                    name: "PersistedLRUCache",
                    package: "PersistedLRUCache",
                    moduleAliases: ["PersistedLRUCacheHybrid": "PersistedLRUCache"]
                ),
            ],
            resources: [
                .process("Resources"),
//                .copy("Resources/CSS/Reader.css"),
//                .process("Resources/CSS/"),
//                .process("Resources/JS/"),
//                .copy("Resources/JS/Readability/"),
//                .copy("Resources/CSS/manabi_panel.css"),
//                .copy("Resources/CSS/manabi_readability.css"),
//                .copy("Resources/JS/manabi_panel.js"),
//                .copy("Resources/JS/manabi_reader.js"),
//                .copy("Resources/JS/popper.min.js"),
//                .copy("Resources/JS/tippy_css_loader.js"),
//                .copy("Resources/JS/tippy.umd.min.js"),
            ],
            linkerSettings: [
//                .unsafeFlags(
//                    ["-Xlinker", "-interposable"],
//                    .when(configuration: .debug))
            ]
        ),
        .testTarget(
            name: "LakeKitTests",
            dependencies: [
                "LakeKit",
                .product(name: "ZIPFoundation", package: "ZipFoundation"),
                .product(name: "KeychainSwift", package: "keychain-swift"),
                .product(name: "RealmSwiftGaps", package: "RealmSwiftGaps"),
            ]),
    ]
)
