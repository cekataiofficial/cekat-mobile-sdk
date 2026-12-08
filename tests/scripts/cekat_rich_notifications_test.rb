# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'rbconfig'
require 'xcodeproj'
require_relative '../../scripts/cekat_rich_notifications'

class CekatRichNotificationsTest < Minitest::Test
  SDK_ROOT = File.expand_path('../..', __dir__)
  SCRIPT = File.join(SDK_ROOT, 'scripts', 'cekat_rich_notifications.rb')
  TARGET = CekatRichNotifications::TARGET_NAME

  def setup
    @directory = Dir.mktmpdir('cekat-rich-notifications ')
    @project_path = File.join(@directory, 'Example.xcodeproj')
    project = Xcodeproj::Project.new(@project_path)
    host = project.new_target(:application, 'Example', :ios, '15.1')
    host.build_configurations.each do |config|
      config.build_settings.merge!(
        'PRODUCT_BUNDLE_IDENTIFIER' => 'com.example.$(APP_FLAVOR)',
        'APP_FLAVOR' => config.name == 'Debug' ? 'debug' : 'release',
        'DEVELOPMENT_TEAM' => config.name == 'Debug' ? 'DEBUGTEAM' : 'RELEASETEAM',
        'CODE_SIGN_STYLE' => 'Automatic',
        'MARKETING_VERSION' => '2.3',
        'CURRENT_PROJECT_VERSION' => '42',
        'IPHONEOS_DEPLOYMENT_TARGET' => '15.1'
      )
    end
    project.save
  end

  def teardown
    FileUtils.remove_entry(@directory)
  end

  def project
    Xcodeproj::Project.open(@project_path)
  end

  def install(**options)
    CekatRichNotifications.install(project_path: @project_path, sdk_root: SDK_ROOT, **options)
  end

  def extension(project = self.project)
    project.targets.find { |target| target.name == TARGET }
  end

  def test_creates_direct_sources_and_is_idempotent
    install
    first = File.binread(File.join(@project_path, 'project.pbxproj'))
    install
    assert_equal first, File.binread(File.join(@project_path, 'project.pbxproj'))
    p = project
    host = p.targets.find { |target| target.name == 'Example' }
    ext = extension(p)
    assert_equal 1, p.targets.count { |target| target.name == TARGET }
    assert_equal 1, host.dependencies.count { |dependency| dependency.target == ext }
    embeds = host.copy_files_build_phases.select { |phase| phase.name == 'Embed Cekat Notification Service' }
    assert_equal 1, embeds.length
    assert_equal '13', embeds.first.dst_subfolder_spec
    assert_equal [ext.product_reference], embeds.first.files.map(&:file_ref)
    assert_includes embeds.first.files.first.settings['ATTRIBUTES'], 'CodeSignOnCopy'
    source_paths = ext.source_build_phase.files.map { |file| file.file_ref.real_path.to_s }
    assert_includes source_paths, File.join(@directory, TARGET, 'NotificationService.swift')
    %w[CekatRichNotificationPayload.swift CekatRichNotificationService.swift].each do |name|
      assert_includes source_paths, File.join(SDK_ROOT, 'ios', 'Sources', 'CekatRichNotifications', name)
    end
    assert_equal 3, source_paths.length
    plist = Xcodeproj::Plist.read_from_path(File.join(@directory, TARGET, 'Info.plist'))
    assert_equal 'com.apple.usernotifications.service', plist['NSExtension']['NSExtensionPointIdentifier']
    assert_equal '$(PRODUCT_MODULE_NAME).NotificationService', plist['NSExtension']['NSExtensionPrincipalClass']
  end

  def test_settings_follow_each_host_configuration_without_modifying_host
    before = project.targets.find { |target| target.name == 'Example' }.build_configurations.to_h { |config| [config.name, config.build_settings.dup] }
    install
    p = project
    host = p.targets.find { |target| target.name == 'Example' }
    ext = extension(p)
    host.build_configurations.each do |config|
      assert_equal before.fetch(config.name), config.build_settings
      settings = ext.build_settings(config.name)
      flavor = config.name == 'Debug' ? 'debug' : 'release'
      assert_equal "com.example.#{flavor}.#{TARGET}", settings['PRODUCT_BUNDLE_IDENTIFIER']
      assert_equal config.build_settings['DEVELOPMENT_TEAM'], settings['DEVELOPMENT_TEAM']
      assert_equal 'Automatic', settings['CODE_SIGN_STYLE']
      assert_equal '15.1', settings['IPHONEOS_DEPLOYMENT_TARGET']
      assert_equal '2.3', settings['MARKETING_VERSION']
      assert_equal '42', settings['CURRENT_PROJECT_VERSION']
    end
    host.build_configurations.each do |config|
      config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = 'com.changed.app'
      config.build_settings['DEVELOPMENT_TEAM'] = 'NEWTEAM'
      config.build_settings['MARKETING_VERSION'] = '3.0'
    end
    p.save
    install
    extension.build_configurations.each do |config|
      assert_equal "com.changed.app.#{TARGET}", config.build_settings['PRODUCT_BUNDLE_IDENTIFIER']
      assert_equal 'NEWTEAM', config.build_settings['DEVELOPMENT_TEAM']
      assert_equal '3.0', config.build_settings['MARKETING_VERSION']
    end
  end


  def test_resolves_project_xcconfig_settings_and_host_plist_versions
    p = project
    host = p.targets.find { |target| target.name == 'Example' }
    File.write(File.join(@directory, 'App.xcconfig'), "TEAM_ID = TEAMFROMCONFIG\nAPP_ID = com.example.config\n")
    config_reference = p.main_group.new_file('App.xcconfig')
    Xcodeproj::Plist.write_to_path({ 'CFBundleShortVersionString' => '5.2', 'CFBundleVersion' => '123' }, File.join(@directory, 'App.plist'))
    host.build_configurations.each do |config|
      config.base_configuration_reference = config_reference
      config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = '$(APP_ID)'
      config.build_settings['DEVELOPMENT_TEAM'] = '$(TEAM_ID)'
      config.build_settings['INFOPLIST_FILE'] = 'App.plist'
    end
    p.save
    install(expected_bundle_id: 'com.example.config')
    extension.build_configurations.each do |config|
      assert_equal "com.example.config.#{TARGET}", config.build_settings['PRODUCT_BUNDLE_IDENTIFIER']
      assert_equal 'TEAMFROMCONFIG', config.build_settings['DEVELOPMENT_TEAM']
      assert_equal '5.2', config.build_settings['MARKETING_VERSION']
      assert_equal '123', config.build_settings['CURRENT_PROJECT_VERSION']
    end
  end

  def test_project_level_team_and_deployment_are_inherited
    p = project
    host = p.targets.find { |target| target.name == 'Example' }
    host.build_configurations.each do |config|
      config.build_settings.delete('DEVELOPMENT_TEAM')
      config.build_settings.delete('IPHONEOS_DEPLOYMENT_TARGET')
    end
    p.build_configurations.each do |config|
      config.build_settings['DEVELOPMENT_TEAM'] = 'PROJECTTEAM'
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '16.0'
    end
    p.save
    install
    extension.build_configurations.each do |config|
      assert_equal 'PROJECTTEAM', config.build_settings['DEVELOPMENT_TEAM']
      assert_equal '16.0', config.build_settings['IPHONEOS_DEPLOYMENT_TARGET']
    end
  end

  def test_rejects_deployment_target_below_sdk_minimum
    p = project
    p.targets.find { |target| target.name == 'Example' }.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '14.0'
    end
    p.save
    error = assert_raises(CekatRichNotifications::Error) { install }
    assert_match(/at least 15.0/, error.message)
    refute File.exist?(File.join(@directory, TARGET))
  end

  def test_expected_bundle_id_mismatch_is_non_destructive
    original = File.binread(File.join(@project_path, 'project.pbxproj'))
    error = assert_raises(CekatRichNotifications::Error) { install(expected_bundle_id: 'com.example.release') }
    assert_match(/Host bundle identifier/, error.message)
    assert_equal original, File.binread(File.join(@project_path, 'project.pbxproj'))
    refute File.exist?(File.join(@directory, TARGET))
  end

  def test_rejects_unmanaged_target_and_directory
    p = project
    p.new_target(:app_extension, TARGET, :ios, '15.1')
    p.save
    error = assert_raises(CekatRichNotifications::Error) { install }
    assert_match(/not managed/, error.message)
    refute File.exist?(File.join(@directory, TARGET))
    p = project
    p.targets.find { |target| target.name == TARGET }.remove_from_project
    p.save
    FileUtils.mkdir_p(File.join(@directory, TARGET))
    File.write(File.join(@directory, TARGET, 'Info.plist'), 'user-owned')
    assert_raises(CekatRichNotifications::Error) { install }
    assert_equal 'user-owned', File.read(File.join(@directory, TARGET, 'Info.plist'))
  end

  def test_rejects_changes_to_generated_files
    install
    file = File.join(@directory, TARGET, 'NotificationService.swift')
    File.write(file, 'user edit')
    error = assert_raises(CekatRichNotifications::Error) { install }
    assert_match(/modified/, error.message)
    assert_equal 'user edit', File.read(file)
  end

  def test_preserves_reformatted_plist_with_react_native_setting
    install
    file = File.join(@directory, TARGET, 'Info.plist')
    plist = Xcodeproj::Plist.read_from_path(file)
    plist['RCTNewArchEnabled'] = true
    Xcodeproj::Plist.write_to_path(plist, file)
    reserialized = File.binread(file)
    install
    assert_equal reserialized, File.binread(file)
    assert_equal true, Xcodeproj::Plist.read_from_path(file)['RCTNewArchEnabled']
  end

  def test_rejects_unrecognized_plist_changes
    install
    file = File.join(@directory, TARGET, 'Info.plist')
    plist = Xcodeproj::Plist.read_from_path(file)
    plist['AdditionalUserSetting'] = 'preserve me'
    Xcodeproj::Plist.write_to_path(plist, file)
    original = File.binread(file)
    assert_match(/modified/, assert_raises(CekatRichNotifications::Error) { install }.message)
    assert_equal original, File.binread(file)
  end

  def test_rejects_changes_to_required_plist_values
    install
    file = File.join(@directory, TARGET, 'Info.plist')
    plist = Xcodeproj::Plist.read_from_path(file)
    plist['NSExtension']['NSExtensionPrincipalClass'] = 'DifferentClass'
    Xcodeproj::Plist.write_to_path(plist, file)
    assert_match(/modified/, assert_raises(CekatRichNotifications::Error) { install }.message)
  end

  def test_rejects_existing_notification_service_extension
    p = project
    other = p.new_target(:app_extension, 'ExistingService', :ios, '15.1')
    other.build_configurations.each { |config| config.build_settings['INFOPLIST_FILE'] = 'ExistingInfo.plist' }
    Xcodeproj::Plist.write_to_path({ 'NSExtension' => { 'NSExtensionPointIdentifier' => 'com.apple.usernotifications.service' } }, File.join(@directory, 'ExistingInfo.plist'))
    p.save
    original = File.binread(File.join(@project_path, 'project.pbxproj'))
    error = assert_raises(CekatRichNotifications::Error) { install }
    assert_match(/ExistingService already exists/, error.message)
    assert_equal original, File.binread(File.join(@project_path, 'project.pbxproj'))
  end

  def test_allows_other_extension_types_without_changing_them
    p = project
    other = p.new_target(:app_extension, 'ShareExtension', :ios, '15.1')
    other.build_configurations.each { |config| config.build_settings['INFOPLIST_FILE'] = 'ShareInfo.plist' }
    Xcodeproj::Plist.write_to_path({ 'NSExtension' => { 'NSExtensionPointIdentifier' => 'com.apple.share-services' } }, File.join(@directory, 'ShareInfo.plist'))
    p.save
    install
    assert_equal 'com.apple.product-type.app-extension', project.targets.find { |target| target.name == 'ShareExtension' }.product_type
    assert extension
  end

  def test_multiple_apps_require_explicit_host
    p = project
    second = p.new_target(:application, 'Other', :ios, '15.1')
    second.build_configurations.each { |config| config.build_settings.merge!('PRODUCT_BUNDLE_IDENTIFIER' => 'com.other.app', 'MARKETING_VERSION' => '1.0', 'CURRENT_PROJECT_VERSION' => '1') }
    p.save
    assert_match(/pass host_target/, assert_raises(CekatRichNotifications::Error) { install }.message)
    install(host_target: 'Other', expected_bundle_id: 'com.other.app')
    p = project
    assert p.targets.find { |target| target.name == 'Other' }.dependencies.any? { |dependency| dependency.target == extension(p) }
    assert_empty p.targets.find { |target| target.name == 'Example' }.dependencies
  end

  def test_podfile_entrypoint_uses_cocoapods_ruby
    podfile = File.join(@directory, 'Podfile')
    File.write(podfile, <<~RUBY)
      require #{SCRIPT.inspect}
      CekatRichNotifications.install(project_path: #{@project_path.inspect}, sdk_root: #{SDK_ROOT.inspect})
      target 'Example' do
      end
    RUBY
    stdout, stderr, status = Open3.capture3('pod', 'ipc', 'podfile-json', podfile)
    assert status.success?, "#{stdout}\n#{stderr}"
    assert extension
  end

  def test_cli_uses_real_project_and_reports_errors
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, SCRIPT, '--project', @project_path, '--sdk-root', SDK_ROOT)
    assert status.success?, "#{stdout}\n#{stderr}"
    assert extension
    _, stderr, status = Open3.capture3(RbConfig.ruby, SCRIPT, '--project', @project_path, '--sdk-root', SDK_ROOT, '--expected-bundle-id', 'com.wrong.app')
    refute status.success?
    assert_match(/Host bundle identifier/, stderr)
  end
end
