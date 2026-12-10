# CocoaPods fallback for apps that have not moved to Swift Package Manager.
# The published plugin bundles the CekatMobile core sources (scripts/release/bundle-ios-core.sh), and
# this pod compiles them together with the plugin. Without that copy, as in this repository, the app's
# Podfile must add the core itself: pod 'CekatMobile', :path => '<SDK checkout>'.
core_dir = 'cekat_mobile/Sources/CekatMobile'
bundled_core = File.directory?(File.join(__dir__, core_dir))

Pod::Spec.new do |s|
  s.name = 'cekat_mobile'
  s.version = '0.2.0-beta.1'
  s.summary = 'Flutter adapter for the Cekat native push SDK.'
  s.description = 'Typed Flutter bridge over the CekatMobile iOS SDK.'
  s.homepage = 'https://github.com/cekataiofficial/cekat-mobile-sdk'
  s.license = { :type => 'MIT', :file => '../LICENSE' }
  s.author = { 'Cekat' => 'support@cekat.ai' }
  s.source = { :git => 'https://github.com/cekataiofficial/cekat-mobile-sdk.git', :tag => s.version.to_s }
  s.dependency 'Flutter'
  s.platform = :ios, '15.0'
  s.swift_version = '5.9'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
  if bundled_core
    s.source_files = 'cekat_mobile/Sources/**/*.swift'
    s.resource_bundles = { 'CekatMobilePrivacy' => ["#{core_dir}/PrivacyInfo.xcprivacy"] }
    s.frameworks = 'Foundation', 'UIKit', 'UserNotifications', 'Security'
    # Same Firebase range as CekatMobile.podspec; 12.x is the last line published to CocoaPods.
    s.dependency 'FirebaseCore', '>= 11.15.0', '< 13.0'
    s.dependency 'FirebaseMessaging', '>= 11.15.0', '< 13.0'
  else
    s.source_files = 'cekat_mobile/Sources/cekat_mobile/**/*.swift'
    s.dependency 'CekatMobile', '0.2.0-beta.1'
  end
end
