#!/usr/bin/env ruby
# frozen_string_literal: true

begin
  require 'xcodeproj'
rescue LoadError => e
  raise LoadError, "Cekat rich notifications require the xcodeproj gem (installed with CocoaPods). Run this script with the same Ruby/Bundler environment as `pod install`: #{e.message}"
end
require 'fileutils'
require 'optparse'
require 'pathname'

module CekatRichNotifications
  class Error < StandardError; end

  TARGET_NAME = 'CekatNotificationService'
  BUNDLE_SUFFIX = ".#{TARGET_NAME}"
  MARKER = 'CekatRichNotificationsGenerator'
  MARKER_VERSION = '1'
  APPLICATION = 'com.apple.product-type.application'
  EXTENSION = 'com.apple.product-type.app-extension'
  SERVICE_POINT = 'com.apple.usernotifications.service'
  SOURCE = <<~SWIFT.freeze
    import UserNotifications

    final class NotificationService: CekatRichNotificationService, @unchecked Sendable {}
  SWIFT
  PLIST = <<~PLIST.freeze
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0">
    <dict>
        <key>CFBundleDevelopmentRegion</key><string>$(DEVELOPMENT_LANGUAGE)</string>
        <key>CFBundleDisplayName</key><string>Cekat Notification Service</string>
        <key>CFBundleExecutable</key><string>$(EXECUTABLE_NAME)</string>
        <key>CFBundleIdentifier</key><string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>
        <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
        <key>CFBundleName</key><string>$(PRODUCT_NAME)</string>
        <key>CFBundlePackageType</key><string>XPC!</string>
        <key>CFBundleShortVersionString</key><string>$(MARKETING_VERSION)</string>
        <key>CFBundleVersion</key><string>$(CURRENT_PROJECT_VERSION)</string>
        <key>NSExtension</key>
        <dict>
            <key>NSExtensionPointIdentifier</key><string>com.apple.usernotifications.service</string>
            <key>NSExtensionPrincipalClass</key><string>$(PRODUCT_MODULE_NAME).NotificationService</string>
        </dict>
    </dict>
    </plist>
  PLIST

  def self.generated_file_matches?(path, name, content)
    return File.binread(path) == content unless name == 'Info.plist'

    actual = Xcodeproj::Plist.read_from_path(path)
    expected = CFPropertyList.native_types(CFPropertyList::List.new(:data => PLIST).value)
    return false unless actual.is_a?(Hash)
    # React Native's CocoaPods post-install updates every native target plist.
    # Preserve that one known boolean while still rejecting unrelated changes.
    if actual.key?('RCTNewArchEnabled')
      return false unless [true, false].include?(actual.delete('RCTNewArchEnabled'))
    end
    actual == expected
  rescue StandardError
    false
  end

  # Resolve settings in the same precedence order as Xcode, without taking the
  # invoking shell's build settings as overrides. Unsupported expressions are
  # rejected rather than generating a subtly wrong extension identity.
  class Settings
    def initialize(project, target, configuration)
      @project, @target, @configuration = project, target, configuration
      @project_config = project.build_configuration_list[configuration.name]
      raise Error, "No project build configuration #{configuration.name.inspect}" unless @project_config
    end

    def value(key, stack = [])
      raise Error, "Recursive build setting #{key} in #{@configuration.name}" if stack.include?(key)
      defaults = { 'CONFIGURATION' => @configuration.name, 'TARGET_NAME' => @target.name,
                   'SRCROOT' => @project.project_dir.to_s, 'PROJECT_DIR' => @project.project_dir.to_s }
      result = defaults[key]
      [@project_config, @configuration].each do |config|
        xcconfig = config.base_configuration_reference
        if config.respond_to?(:base_configuration_reference_anchor) && config.base_configuration_reference_anchor
          raise Error, "Synchronized xcconfig layouts are not supported (#{config.name})"
        end
        file_values = if xcconfig && xcconfig.real_path.exist?
                        Xcodeproj::Config.new(xcconfig.real_path).to_hash
                      else
                        {}
                      end
        [file_values, config.build_settings].each do |settings|
          conditional = settings.keys.find { |k| k.start_with?("#{key}[") }
          raise Error, "Conditional #{key} (#{conditional}) is unsupported for #{@target.name}/#{config.name}" if conditional
          raw = settings[key]
          next if raw.nil?
          raise Error, "Non-string #{key} in #{@target.name}/#{config.name}" unless raw.is_a?(String) || raw.is_a?(Numeric)
          raw = raw.to_s.gsub(/\$\(inherited\)|\$\{inherited\}/, result.to_s)
          result = raw.gsub(/\$\(([^)]+)\)|\$\{([^}]+)\}/) do
            variable = Regexp.last_match(1) || Regexp.last_match(2)
            replacement = value(variable, stack + [key])
            raise Error, "Cannot resolve #{variable} in #{key} for #{@target.name}/#{config.name}" if replacement.nil? || replacement.empty?
            replacement
          end
          raise Error, "Unsupported build setting expression in #{key} for #{@target.name}/#{config.name}" if result.include?('$')
        end
      end
      result
    end
  end

  def self.install(project_path:, sdk_root:, host_target: nil, expected_bundle_id: nil)
    project_path = File.expand_path(project_path.to_s)
    sdk_root = File.realpath(sdk_root.to_s)
    unless project_path.end_with?('.xcodeproj') && File.file?(File.join(project_path, 'project.pbxproj'))
      raise Error, "Expected an existing .xcodeproj path, got #{project_path}"
    end
    source_dir = File.join(sdk_root, 'ios', 'Sources', 'CekatRichNotifications')
    sdk_sources = Dir.glob(File.join(source_dir, '**', '*.swift')).sort
    required = %w[CekatRichNotificationPayload.swift CekatRichNotificationService.swift]
    unless required.all? { |name| File.file?(File.join(source_dir, name)) }
      raise Error, "SDK rich notification Swift sources not found in #{source_dir}"
    end
    project = Xcodeproj::Project.open(project_path)
    ios_dir = project.project_dir.to_s
    unless project.root_object.project_dir_path.to_s.empty? && project.root_object.project_root.to_s.empty?
      raise Error, 'Nonstandard Xcode projectDirPath/projectRoot is not supported'
    end
    apps = project.targets.select { |target| target.respond_to?(:product_type) && target.product_type == APPLICATION }
    host = if host_target
             matches = apps.select { |target| target.name == host_target }
             raise Error, "Expected one application target named #{host_target.inspect}; found #{matches.length}" unless matches.length == 1
             matches.first
           else
             raise Error, "Expected one application target, found #{apps.map(&:name).inspect}; pass host_target: or --host" unless apps.length == 1
             apps.first
           end
    raise Error, "#{host.name} has no build configurations" if host.build_configurations.empty?
    names = host.build_configurations.map(&:name)
    raise Error, "Duplicate build configurations in #{host.name}" unless names.uniq == names

    host_settings = host.build_configurations.to_h do |config|
      settings = Settings.new(project, host, config)
      bundle = settings.value('PRODUCT_BUNDLE_IDENTIFIER')
      unless bundle && bundle.match?(/\A[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z/)
        raise Error, "Set a resolvable PRODUCT_BUNDLE_IDENTIFIER for #{host.name}/#{config.name} (got #{bundle.inspect})"
      end
      if expected_bundle_id && bundle != expected_bundle_id
        raise Error, "Host bundle identifier for #{host.name}/#{config.name} is #{bundle.inspect}, expected #{expected_bundle_id.inspect}"
      end
      values = { 'PRODUCT_BUNDLE_IDENTIFIER' => bundle + BUNDLE_SUFFIX }
      %w[DEVELOPMENT_TEAM CODE_SIGN_STYLE IPHONEOS_DEPLOYMENT_TARGET MARKETING_VERSION CURRENT_PROJECT_VERSION].each do |key|
        values[key] = settings.value(key)
      end
      plist_path = settings.value('INFOPLIST_FILE')
      plist_file = plist_path && File.expand_path(plist_path, ios_dir)
      plist = plist_file && File.file?(plist_file) ? Xcodeproj::Plist.read_from_path(plist_file) : {}
      { 'MARKETING_VERSION' => 'CFBundleShortVersionString', 'CURRENT_PROJECT_VERSION' => 'CFBundleVersion' }.each do |key, plist_key|
        # A literal plist value overrides even an otherwise present build setting.
        # Resolve plist variable references against the host, not the extension.
        actual = plist[plist_key]
        if actual
          actual = actual.to_s.gsub(/\$\(([^)]+)\)|\$\{([^}]+)\}/) do
            variable = Regexp.last_match(1) || Regexp.last_match(2)
            replacement = settings.value(variable)
            raise Error, "Cannot resolve #{variable} in host #{plist_key} for #{config.name}" if replacement.nil? || replacement.empty?
            replacement
          end
          raise Error, "Unsupported host #{plist_key} in #{config.name}" if actual.include?('$')
          values[key] = actual
        end
        raise Error, "Set #{key} or #{plist_key} in the host Info.plist for #{host.name}/#{config.name}" if values[key].nil? || values[key].empty?
      end
      deployment = values['IPHONEOS_DEPLOYMENT_TARGET']
      unless deployment && deployment.match?(/\A\d+(?:\.\d+)*\z/) && Gem::Version.new(deployment) >= Gem::Version.new('15.0')
        raise Error, "Set IPHONEOS_DEPLOYMENT_TARGET to at least 15.0 for #{host.name}/#{config.name} (got #{deployment.inspect})"
      end
      [config.name, values]
    end

    targets = project.targets.select { |target| target.name == TARGET_NAME }
    raise Error, "Multiple targets named #{TARGET_NAME}" if targets.length > 1
    target = targets.first
    attributes = project.root_object.attributes['TargetAttributes'] || {}
    marker = target && (attributes[target.uuid] || {})[MARKER]
    if target && (marker != MARKER_VERSION || !target.respond_to?(:product_type) || target.product_type != EXTENSION)
      raise Error, "Target #{TARGET_NAME} already exists and is not managed by Cekat; remove or integrate it manually"
    end
    if target && (attributes[target.uuid] || {})['CekatHostTarget'] != host.uuid
      raise Error, "#{TARGET_NAME} is managed for a different host target; remove it before changing hosts"
    end

    # Apple permits only one notification service extension per app. Never
    # modify or replace a pre-existing one. Unknown extension layouts are
    # rejected because their extension point cannot safely be determined.
    project.targets.select { |item| item.respond_to?(:product_type) && item.product_type == EXTENSION && item != target }.each do |other|
      other.build_configurations.each do |config|
        settings = Settings.new(project, other, config)
        point = settings.value('INFOPLIST_KEY_NSExtension_NSExtensionPointIdentifier')
        if !point || point.empty?
          plist_path = settings.value('INFOPLIST_FILE')
          path = plist_path && File.expand_path(plist_path, ios_dir)
          unless path && File.file?(path)
            raise Error, "Cannot inspect extension #{other.name}/#{config.name}; its Info.plist is unavailable or generated. Integrate notification handling manually"
          end
          plist = Xcodeproj::Plist.read_from_path(path)
          point = plist.fetch('NSExtension', {})['NSExtensionPointIdentifier']
        end
        raise Error, "Notification service extension #{other.name} already exists; integrate Cekat in that extension manually" if point == SERVICE_POINT
        raise Error, "Cannot determine extension point for #{other.name}/#{config.name}" if !point || point.empty? || point.include?('$')
      end
    end

    directory = File.join(ios_dir, TARGET_NAME)
    generated = { 'NotificationService.swift' => SOURCE, 'Info.plist' => PLIST }
    if File.exist?(directory) || File.symlink?(directory)
      raise Error, "#{directory} exists but is not managed by Cekat" unless target
      raise Error, "#{directory} must be a real directory, not a symlink" unless File.directory?(directory) && !File.symlink?(directory)
      generated.each do |name, content|
        path = File.join(directory, name)
        if File.symlink?(path) || (File.exist?(path) && (!File.file?(path) || !generated_file_matches?(path, name, content)))
          raise Error, "Generated file #{path} was modified or is not a regular file; refusing to overwrite it"
        end
      end
    end
    groups = project.main_group.children.select { |child| child.display_name == TARGET_NAME }
    raise Error, "Project group #{TARGET_NAME} conflicts with the generated group" if groups.length > 1 || (groups.any? && !target)
    group = groups.first
    if group && (!group.isa.eql?('PBXGroup') || group.path || group.source_tree != '<group>')
      raise Error, "Project group #{TARGET_NAME} has an unsupported layout"
    end
    if target
      raise Error, "Managed target #{TARGET_NAME} has no product reference" unless target.product_reference
      raise Error, "Duplicate build configurations in #{TARGET_NAME}" unless target.build_configurations.map(&:name).uniq.length == target.build_configurations.length
      source_paths = (attributes[target.uuid] || {})['CekatSourcePaths']
      raise Error, "Managed target #{TARGET_NAME} has no source ownership metadata" unless source_paths.is_a?(Array)
      unless group
        raise Error, "Managed target #{TARGET_NAME} has no generated project group"
      end
    end

    # Reserve our own embedding phase so other extension phases remain intact.
    phase_name = 'Embed Cekat Notification Service'
    phases = host.copy_files_build_phases.select { |phase| phase.name == phase_name }
    raise Error, "Conflicting #{phase_name} build phase" if phases.length > 1 || (phases.any? && !target)
    phase = phases.first
    if phase && (phase.dst_subfolder_spec != '13' || !phase.dst_path.to_s.empty? || phase.files.any? { |file| file.file_ref != target.product_reference })
      raise Error, "Conflicting #{phase_name} build phase; refusing to change it"
    end
    if target && host.copy_files_build_phases.any? { |copy| copy != phase && copy.files.any? { |file| file.file_ref == target.product_reference } }
      raise Error, "#{TARGET_NAME} is already embedded in another build phase; remove the conflicting embedding"
    end
    expected_paths = generated.keys.map { |name| File.join(TARGET_NAME, name) } + sdk_sources.map { |path| Pathname.new(path).relative_path_from(Pathname.new(ios_dir)).to_s }
    if group
      expected_paths.each do |path|
        references = group.files.select { |file| file.path == path }
        if references.length > 1 || references.any? { |file| file.source_tree != 'SOURCE_ROOT' }
          raise Error, "Conflicting project file reference #{path} in #{TARGET_NAME}"
        end
      end
    end
    product_conflict = project.products_group.files.any? { |file| file.path == "#{TARGET_NAME}.appex" && (!target || file != target.product_reference) }
    raise Error, "Unmanaged #{TARGET_NAME}.appex product reference already exists" if product_conflict

    # All collision checks precede filesystem and project writes.
    target ||= project.new_target(:app_extension, TARGET_NAME, :ios, nil, nil, :swift)
    # Xcode ignores configurations not selected by the host. Preserve any old
    # configuration rather than deleting user changes to the extension.
    (names - target.build_configurations.map(&:name)).each do |name|
      config = project.new(Xcodeproj::Project::Object::XCBuildConfiguration)
      config.name = name
      target.build_configuration_list.build_configurations << config
    end
    attributes = (project.root_object.attributes['TargetAttributes'] ||= {})
    target_attributes = (attributes[target.uuid] ||= {})
    target_attributes[MARKER] = MARKER_VERSION
    target_attributes['CekatHostTarget'] = host.uuid
    group ||= project.main_group.new_group(TARGET_NAME)
    expected_paths.each do |path|
      reference = group.files.find { |file| file.path == path && file.source_tree == 'SOURCE_ROOT' }
      unless reference
        reference = group.new_file(path, :project)
      end
      target.add_file_references([reference]) if path.end_with?('.swift')
    end
    # Remove only old SDK Swift references owned by this generator when the SDK
    # moves. Keep extra user-added group entries and build settings untouched.
    old_paths = target_attributes['CekatSourcePaths'] || []
    group.files.select { |file| old_paths.include?(file.path) && !expected_paths.include?(file.path) }.each do |file|
      target.source_build_phase.files.select { |build_file| build_file.file_ref == file }.each(&:remove_from_project)
      group.children.delete(file)
    end
    target_attributes['CekatSourcePaths'] = expected_paths.drop(generated.length)
    target.build_configurations.each do |config|
      values = host_settings[config.name]
      next unless values
      config.build_settings.merge!(
        'APPLICATION_EXTENSION_API_ONLY' => 'YES',
        'GENERATE_INFOPLIST_FILE' => 'NO',
        'INFOPLIST_FILE' => "#{TARGET_NAME}/Info.plist",
        'LD_RUNPATH_SEARCH_PATHS' => ['$(inherited)', '@executable_path/Frameworks', '@executable_path/../../Frameworks'],
        'PRODUCT_NAME' => '$(TARGET_NAME)',
        'SKIP_INSTALL' => 'YES',
        'SWIFT_VERSION' => '5.0'
      )
      values.each do |key, value|
        value.nil? || value.empty? ? config.build_settings.delete(key) : config.build_settings[key] = value
      end
    end
    host.add_dependency(target)
    phase ||= host.new_copy_files_build_phase(phase_name)
    phase.dst_subfolder_spec = '13'
    phase.dst_path = ''
    build_file = phase.add_file_reference(target.product_reference, true)
    build_file.settings = { 'ATTRIBUTES' => ['RemoveHeadersOnCopy', 'CodeSignOnCopy'] }
    FileUtils.mkdir_p(directory)
    generated.each do |name, content|
      path = File.join(directory, name)
      File.write(path, content) unless File.file?(path)
    end
    project.save
    target
  rescue Errno::ENOENT => e
    raise Error, "Project or SDK path does not exist: #{e.message}"
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    options = {}
    parser = OptionParser.new do |opts|
      opts.banner = 'Usage: ruby cekat_rich_notifications.rb --project PATH.xcodeproj --sdk-root PATH [--host TARGET] [--expected-bundle-id HOST_ID]'
      opts.on('--project PATH', 'Xcode project path') { |value| options[:project_path] = value }
      opts.on('--sdk-root PATH', 'Cekat SDK root') { |value| options[:sdk_root] = value }
      opts.on('--host TARGET', 'Application target name') { |value| options[:host_target] = value }
      opts.on('--expected-bundle-id ID', 'Require every host configuration to use this bundle ID') { |value| options[:expected_bundle_id] = value }
    end
    parser.parse!
    raise OptionParser::MissingArgument, '--project and --sdk-root are required' unless options[:project_path] && options[:sdk_root]
    raise OptionParser::InvalidArgument, ARGV.join(' ') unless ARGV.empty?
    CekatRichNotifications.install(**options)
  rescue CekatRichNotifications::Error, OptionParser::ParseError => e
    warn "Cekat rich notifications: #{e.message}"
    exit 1
  end
end
