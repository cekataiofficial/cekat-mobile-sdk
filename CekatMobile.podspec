Pod::Spec.new do |s|
  s.name = 'CekatMobile'
  s.version = '0.2.0-beta.1'
  s.summary = 'Cekat native push SDK and shared Flutter/Expo lifecycle bridge.'
  s.homepage = 'https://github.com/cekataiofficial/cekat-mobile-sdk'
  s.license = { :type => 'MIT', :file => 'LICENSE' }
  s.author = { 'Cekat' => 'support@cekat.ai' }
  s.source = { :git => "#{s.homepage}.git", :tag => "v#{s.version}" }
  s.platform = :ios, '15.0'
  s.swift_version = '6.0'
  s.module_name = 'CekatMobile'
  s.source_files = 'ios/Sources/CekatMobile/**/*.swift'
  s.resource_bundles = { 'CekatMobilePrivacy' => ['ios/Sources/CekatMobile/PrivacyInfo.xcprivacy'] }
  s.frameworks = 'Foundation', 'UIKit', 'UserNotifications', 'Security'
  # A range, not a pin: the app's other Firebase pods usually choose the version. Firebase 12.x is the
  # last line published to CocoaPods; Package.swift allows 13.x for Swift Package Manager.
  s.dependency 'FirebaseCore', '>= 11.15.0', '< 13.0'
  s.dependency 'FirebaseMessaging', '>= 11.15.0', '< 13.0'
end
