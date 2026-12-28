# Offline alternative when XcodeGen is unavailable. Reuse project.yml so
# identifiers, privacy strings and deployment targets have one source of truth.
require 'xcodeproj'
require 'yaml'
spec = YAML.safe_load(File.read('project.yml'))
team = ENV['DEVELOPMENT_TEAM']
project = Xcodeproj::Project.new(spec.fetch('name') + '.xcodeproj')
files = {}
spec.fetch('targets').each do |name, definition|
  platform = definition.fetch('platform')
  target = project.new_target(:application, name, platform == 'iOS' ? :ios : :osx,
                              spec['options']['deploymentTarget'][platform])
  definition['sources'].each do |folder|
    files[folder] ||= begin
      group = project.new_group(folder, folder)
      Dir.children(folder).sort.grep(/\.(swift|xcassets)$/).map { |file| group.new_file(file) }
    end
    files[folder].each do |file|
      phase = file.path.end_with?('.swift') ? target.source_build_phase : target.resources_build_phase
      phase.add_file_reference(file)
    end
  end
  info = definition['info']
  props = {
    'CFBundleIdentifier' => '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleExecutable' => '$(EXECUTABLE_NAME)',
    'CFBundlePackageType' => 'APPL', 'CFBundleInfoDictionaryVersion' => '6.0',
    'CFBundleDevelopmentRegion' => 'zh_CN'
  }.merge(info['properties'])
  props['LSRequiresIPhoneOS'] = true if platform == 'iOS'
  Xcodeproj::Plist.write_to_path(props, info['path'])
  settings = spec['settings']['base'].merge(definition['settings']['base'])
  settings['DEVELOPMENT_TEAM'] = team if team && !team.empty?
  target.build_configurations.each do |cfg|
    cfg.build_settings.merge!(settings)
    cfg.build_settings['INFOPLIST_FILE'] = info['path']
    cfg.build_settings['ENABLE_USER_SCRIPT_SANDBOXING'] = 'YES'
    cfg.build_settings.delete('ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME')
    cfg.build_settings['SWIFT_OPTIMIZATION_LEVEL'] = '-Onone' if cfg.name == 'Debug'
  end
  target.product_reference.path = settings['PRODUCT_NAME'] + '.app'
  scheme = Xcodeproj::XCScheme.new
  scheme.configure_with_targets(target, nil, launch_target: true)
  scheme.save_as(project.path, name, true)
end
project.save
