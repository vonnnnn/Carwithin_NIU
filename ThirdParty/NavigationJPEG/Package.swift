// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NavigationJPEG",
    products: [.library(name: "NavigationJPEG", targets: ["NavigationJPEG"])],
    targets: [
        .target(name: "NavigationJPEG", path: ".",
                sources: ["NavigationJPEG.cc", "lib", "hwy"],
                publicHeadersPath: "include",
                cxxSettings: [.headerSearchPath("."), .headerSearchPath("jpeg"),
                              .define("HWY_COMPILE_ONLY_STATIC")])
    ],
    cxxLanguageStandard: .cxx17
)
