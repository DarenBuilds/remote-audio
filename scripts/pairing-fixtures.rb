# Dedicated iOS Simulator targets. Xcode supplies the simulated application
# identifier and uses Sign to Run Locally, never a development certificate.
require 'xcodeproj'
require 'pathname'
require 'fileutils'
root = Pathname.pwd
out = root + 'build/RemoteAudio17/FixtureProject'
FileUtils.mkdir_p(out)
project = Xcodeproj::Project.new((out + 'PairingFixtures.xcodeproj').to_s)
app = 'org.example.remoteaudio.simfixture'
inputs = Dir['Shared/*.swift', 'iOS/*.swift'].sort.map { |p| root + p }
inputs += %w[Signals LifecycleCheck Pad PairingPadCheck TerminalScenario].map { |p| root + "e2e/duplex/#{p}.swift" }
legacy = [root + 'e2e/duplex/PairingLegacyPad.swift']
[['LegacyPad', 11, legacy], ['FixturePad', 17, inputs]].each do |name, version, paths|
  target = project.new_target(:application, name, :ios, '17.0')
  group = project.new_group(name)
  paths.each do |file|
    raise "Missing #{file.basename}" unless file.file?
    ref = group.new_file(file.relative_path_from(out).to_s)
    target.source_build_phase.add_file_reference(ref)
  end
  info = {
    'CFBundleIdentifier' => '$(PRODUCT_BUNDLE_IDENTIFIER)', 'CFBundleExecutable' => '$(EXECUTABLE_NAME)',
    'CFBundleVersion' => version.to_s, 'CFBundleShortVersionString' => (version == 11 ? '0.4.0' : '0.6.0'),
    'CFBundleName' => name, 'CFBundleDisplayName' => 'Remote Audio', 'LSRequiresIPhoneOS' => true,
    'CFBundlePackageType' => 'APPL', 'CFBundleInfoDictionaryVersion' => '6.0',
    'UIBackgroundModes' => ['audio'], 'UILaunchScreen' => {},
    'UISupportedInterfaceOrientations' => %w[UIInterfaceOrientationPortrait UIInterfaceOrientationPortraitUpsideDown
                                           UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight]
  }
  Xcodeproj::Plist.write_to_path(info, (out + "#{name}.plist").to_s)
  target.build_configurations.each do |cfg|
    cfg.build_settings.merge!({
      'PRODUCT_BUNDLE_IDENTIFIER' => app, 'PRODUCT_NAME' => name, 'SWIFT_VERSION' => '5.0',
      'SDKROOT' => 'iphonesimulator', 'SUPPORTED_PLATFORMS' => 'iphonesimulator', 'TARGETED_DEVICE_FAMILY' => '2',
      'INFOPLIST_FILE' => "#{name}.plist", 'GENERATE_INFOPLIST_FILE' => 'NO',
      'SWIFT_ACTIVE_COMPILATION_CONDITIONS' => 'DUPLEX_SCENARIO PAIRING_SIMULATOR',
      'CODE_SIGN_IDENTITY' => '-', 'DEVELOPMENT_TEAM' => '', 'ENABLE_USER_SCRIPT_SANDBOXING' => 'YES'
    })
  end
  scheme = Xcodeproj::XCScheme.new
  scheme.configure_with_targets(target, nil, launch_target: true)
  scheme.save_as(project.path, name, true)
end
app_target = project.targets.find { |t| t.name == 'FixturePad' }
tests = project.new_target(:ui_test_bundle, 'RemoteAudioUITests', :ios, '17.0')
tests.add_dependency(app_target)
file = root + 'e2e/duplex/TabletUI.swift'
tests.source_build_phase.add_file_reference(project.new_group('UI tests').new_file(file.relative_path_from(out).to_s))
tests.build_configurations.each do |cfg|
  cfg.build_settings.merge!({
    'PRODUCT_BUNDLE_IDENTIFIER' => app + '.uitests', 'PRODUCT_NAME' => 'RemoteAudioUITests',
    'SWIFT_VERSION' => '5.0', 'SDKROOT' => 'iphonesimulator', 'SUPPORTED_PLATFORMS' => 'iphonesimulator',
    'TARGETED_DEVICE_FAMILY' => '2', 'TEST_TARGET_NAME' => 'FixturePad', 'GENERATE_INFOPLIST_FILE' => 'YES',
    'CODE_SIGN_IDENTITY' => '-', 'DEVELOPMENT_TEAM' => '', 'ENABLE_USER_SCRIPT_SANDBOXING' => 'YES'
  })
end
scheme = Xcodeproj::XCScheme.new
scheme.configure_with_targets(app_target, tests, launch_target: true)
scheme.test_action.xml_element.attributes['systemAttachmentLifetime'] = 'keepAlways'
scheme.save_as(project.path, 'RemoteAudioUITests', true)
project.save
