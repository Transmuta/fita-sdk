# The native module of @fita-sh/react-native-replay on iOS. The recording itself is the FitaReplay product of the Fita Swift
# package, which goes in the pod of @fita-sh/react-native, beside Fita: with one copy of the package in each pod, the
# recording would follow the Fita nobody started (and, with frameworks, Xcode refuses to build it). So this pod has no Swift,
# and finds what it needs in the other one when the app runs (FitaReplayHost).
require "json"

package = JSON.parse(File.read(File.join(__dir__, "package.json")))

Pod::Spec.new do |s|
  s.name         = "FitaReactNativeReplay"
  s.version      = package["version"]
  s.summary      = package["description"]
  s.homepage     = package["homepage"]
  s.license      = package["license"]
  s.authors      = "Transmuta"
  s.platforms    = { :ios => "15.1" }
  s.source       = { :git => "https://github.com/Transmuta/fita-sdk.git", :tag => "react-native-v#{s.version}" }
  s.source_files = "ios/**/*.{h,mm}"
  # Objective-C++, like the codegen spec: kept out of the module
  s.private_header_files = "ios/**/*.h"

  # no s.dependency on "FitaReactNative", which the app has anyway: with static libraries, React Native moves the module map of
  # the pod with a Swift package, and the pods that depend on it look for it where it was
  install_modules_dependencies(s)

  # spm_dependency only asks for the name of the pod the product goes in
  spm_dependency(Struct.new(:name).new("FitaReactNative"),
    url: ENV["FITA_SWIFT_PATH"] || "https://github.com/Transmuta/fita-swift.git",
    requirement: { kind: "upToNextMinorVersion", minimumVersion: "0.1.0" },
    products: ["FitaReplay"]
  )
end
