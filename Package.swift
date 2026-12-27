// swift-tools-version: 6.2
import PackageDescription

// Chroma — an Apple silicon–native image editor.
// Module graph (arrows = "depends on"):
//   ChromaApp → ChromaUI → { ChromaRender, ChromaTools, ChromaIO } → ChromaCore
//   (ChromaUI also depends on ChromaCore directly.)
//   ChromaCore, ChromaIO, ChromaRender, ChromaUI → PrismColorCore, PrismColorApple
//   (ChromaRender adds PrismColorMetal; ChromaUI and the test targets add PrismColorCatalog.)
// Apple frameworks and first-party suite packages only. No third-party packages.

let strict: [SwiftSetting] = []

// Most of what the tests wait for is pixel loops, which run many times slower without the optimizer. CI sets
// CHROMA_FAST_TESTS to optimize the modules that hold them in debug builds too. Assertions and `#if DEBUG` stay on.
let engine: [SwiftSetting] = strict + (Context.environment["CHROMA_FAST_TESTS"] == "1" ? [
    .unsafeFlags(["-O", "-assert-config", "Debug"], .when(configuration: .debug)),
] : [])

let integration: [Target.Dependency] = [
    "ChromaCore", "ChromaRender", "ChromaTools", "ChromaIO", "ChromaUI",
    .product(name: "PrismColorCatalog", package: "PrismColor"),
]

let package = Package(
    name: "Chroma",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "Chroma", targets: ["ChromaApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/Braylindorf/PrismColor", exact: "1.1.0"),
    ],
    targets: [
        .target(name: "ChromaCore", dependencies: [
            .product(name: "PrismColorCore", package: "PrismColor"),
            .product(name: "PrismColorApple", package: "PrismColor"),
        ], swiftSettings: engine),
        // Metal shader sources live in Swift string literals, so the renderer needs no resource bundle:
        // scripts/bundle.sh can precompile them into the app, and MetalContext compiles them otherwise.
        .target(name: "ChromaRender", dependencies: [
            "ChromaCore",
            .product(name: "PrismColorCore", package: "PrismColor"),
            .product(name: "PrismColorApple", package: "PrismColor"),
            .product(name: "PrismColorMetal", package: "PrismColor"),
        ], swiftSettings: engine),
        .target(name: "ChromaTools", dependencies: ["ChromaCore"], swiftSettings: engine),
        .target(name: "ChromaIO", dependencies: [
            "ChromaCore",
            .product(name: "PrismColorCore", package: "PrismColor"),
            .product(name: "PrismColorApple", package: "PrismColor"),
        ], swiftSettings: engine),
        .target(
            name: "ChromaUI",
            dependencies: ["ChromaCore", "ChromaRender", "ChromaTools", "ChromaIO",
                           .product(name: "PrismColorCore", package: "PrismColor"),
                           .product(name: "PrismColorApple", package: "PrismColor"),
                           .product(name: "PrismColorCatalog", package: "PrismColor")],
            resources: [.process("Resources/AppIcon.png"), .process("Resources/StartArtwork.jpg"), .copy("Resources/PressProfiles")],
            swiftSettings: strict + [.defaultIsolation(MainActor.self)]
        ),
        .executableTarget(
            name: "ChromaApp",
            dependencies: ["ChromaUI"],
            swiftSettings: strict + [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(name: "ChromaCoreTests", dependencies: [
            "ChromaCore", .product(name: "PrismColorCatalog", package: "PrismColor"),
        ]),
        .testTarget(name: "ChromaRenderTests", dependencies: [
            "ChromaCore", "ChromaRender", .product(name: "PrismColorCatalog", package: "PrismColor"),
        ]),
        .testTarget(name: "ChromaToolsTests", dependencies: ["ChromaCore", "ChromaTools"]),
        .testTarget(name: "ChromaIOTests", dependencies: [
            "ChromaCore", "ChromaIO", .product(name: "PrismColorCatalog", package: "PrismColor"),
        ], resources: [.copy("Fixtures")]),
        // Helpers the integration tests share. It holds no tests: they would run again in every target that links it.
        // Its @testable imports need -enable-testing, so a release build without that flag has to name a product.
        .target(name: "ChromaTestSupport", dependencies: integration, path: "Tests/ChromaTestSupport"),
        // These drive EditorSession with the real tools, engines and file formats, one target per area.
        .testTarget(name: "ChromaInterfaceTests", dependencies: integration + ["ChromaTestSupport"]),
        .testTarget(name: "ChromaGeometryTests", dependencies: integration + ["ChromaTestSupport"]),
        .testTarget(name: "ChromaPaintingTests", dependencies: integration + ["ChromaTestSupport"]),
        .testTarget(name: "ChromaDocumentTests", dependencies: integration + ["ChromaTestSupport"],
                    resources: [.copy("Fixtures")]),
        // End-to-end workflows, the tool harnesses, adversarial suites and benchmarks.
        .testTarget(name: "ChromaIntegrationTests", dependencies: integration + ["ChromaTestSupport"]),
    ]
)
