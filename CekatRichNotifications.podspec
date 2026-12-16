Pod::Spec.new do |s|
  s.name = 'CekatRichNotifications'
  s.version = '0.2.0-beta.1'
  s.summary = 'Cekat iOS single-image notification service extension.'
  s.homepage = 'https://github.com/cekataiofficial/cekat-mobile-sdk'
  s.license = { :type => 'MIT', :file => 'LICENSE' }
  s.author = { 'Cekat' => 'support@cekat.ai' }
  s.source = { :git => "#{s.homepage}.git", :tag => "v#{s.version}" }
  s.platform = :ios, '15.0'
  s.swift_version = '6.0'
  s.source_files = 'ios/Sources/CekatRichNotifications/**/*.swift'
  s.frameworks = 'Foundation', 'UserNotifications'
  s.pod_target_xcconfig = { 'APPLICATION_EXTENSION_API_ONLY' => 'YES' }
end
