require 'json'
package = JSON.parse(File.read(File.join(__dir__, '..', 'package.json')))

Pod::Spec.new do |s|
  s.name = 'CekatPushExpo'
  s.version = package['version']
  s.summary = package['description']
  s.description = 'Expo Modules adapter over the CekatMobile iOS SDK, which the config plugin adds as a local pod.'
  s.license = { :type => 'MIT', :file => '../LICENSE' }
  s.author = 'Cekat'
  s.homepage = 'https://cekat.ai'
  s.platform = :ios, '16.4'
  s.swift_version = '5.9'
  s.source = { :git => 'https://github.com/cekataiofficial/cekat-mobile-sdk.git', :tag => s.version.to_s }
  s.static_framework = true
  s.dependency 'ExpoModulesCore'
  s.dependency 'CekatMobile', '0.2.0-beta.1'
  s.source_files = '**/*.{h,m,mm,swift}'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
