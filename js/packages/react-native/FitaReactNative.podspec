# The native module of @fita-sh/react-native on iOS, with Fita's iOS SDK (the Fita Swift package) inside,
# through the Swift Package Manager (spm_dependency, from React Native 0.75 on). Until the Swift package is
# published, FITA_SWIFT_PATH=<fita-sdk>/swift on pod install uses the local folder (React Native 0.84 and
# later accept the path in place of the URL).
#
# This is the only pod with the Swift package in it. For the session recording, the podspec of
# @fita-sh/react-native-replay asks for one more product here, instead of taking the package for itself: with frameworks,
# each pod would get a copy of Fita of its own, and the recording would be of the one nobody started.
require "json"

package = JSON.parse(File.read(File.join(__dir__, "package.json")))

Pod::Spec.new do |s|
  s.name         = "FitaReactNative"
  s.version      = package["version"]
  s.summary      = package["description"]
  s.homepage     = package["homepage"]
  s.license      = package["license"]
  s.authors      = "Transmuta"
  s.platforms    = { :ios => "15.1" }
  s.source       = { :git => "https://github.com/Transmuta/fita-sdk.git", :tag => "react-native-v#{s.version}" }
  s.source_files = "ios/**/*.{h,mm,swift}"
  # the header is Objective-C++ (the codegen spec is C++): kept out of the module, which the Swift in this pod
  # imports, or the Swift compiler would have to read C++
  s.private_header_files = "ios/**/*.h"
  s.swift_version = "6.0"

  install_modules_dependencies(s)

  spm_dependency(s,
    url: ENV["FITA_SWIFT_PATH"] || "https://github.com/Transmuta/fita-swift.git",
    requirement: { kind: "upToNextMinorVersion", minimumVersion: "0.2.0" },
    products: ["Fita"]
  )
end
