// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "UltraLuau",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "UltraLuau", targets: ["UltraLuau"])],
    targets: [
        .target(name: "UltraLuau", cxxSettings: [
            .headerSearchPath("Common/include"),
            .headerSearchPath("Ast/include"),
            .headerSearchPath("Bytecode/include"),
            .headerSearchPath("Compiler/include"),
            .headerSearchPath("VM/include")
        ])
    ],
    cxxLanguageStandard: .cxx17
)
