#!/usr/bin/env ruby
# frozen_string_literal: true

# Updates MARKETING_VERSION (and optionally CURRENT_PROJECT_VERSION) on the
# macOS app targets ("Textream" and "TextreamAppStore") without touching the
# independent marketing version of TextreamiOS or test bundles.
#
# Usage:
#   set-macos-marketing-version.rb <version> [project.pbxproj] [--build-number <int>]

args = ARGV.dup
build_number = nil
if (idx = args.index("--build-number"))
  build_number = args[idx + 1]
  abort "Missing or invalid value for --build-number (expected positive integer)" unless build_number && build_number.match?(/\A[1-9]\d*\z/)
  args.slice!(idx, 2)
end

version = args.fetch(0) do
  abort "Usage: #{$PROGRAM_NAME} <version> [project.pbxproj] [--build-number <int>]"
end

unless version.match?(/\A\d+(?:\.\d+){0,2}\z/)
  abort "Invalid Apple marketing version: #{version.inspect}"
end

project_path = args[1] || File.expand_path(
  "../Textream/Textream.xcodeproj/project.pbxproj",
  __dir__
)
source = File.binread(project_path)

native_targets = source[/\/\* Begin PBXNativeTarget section \*\/.*?\/\* End PBXNativeTarget section \*\//m]
abort "PBXNativeTarget section not found" unless native_targets

configuration_lists = source[/\/\* Begin XCConfigurationList section \*\/.*?\/\* End XCConfigurationList section \*\//m]
abort "XCConfigurationList section not found" unless configuration_lists

target_names = %w[Textream TextreamAppStore].select do |name|
  native_targets.match?(/^\s*[0-9A-F]+ \/\* #{Regexp.escape(name)} \*\/ = \{/m)
end
abort 'No macOS app target ("Textream") found' unless target_names.include?("Textream")

updated = source.dup
total_configs = 0

target_names.each do |target_name|
  target = native_targets.match(
    /^\s*[0-9A-F]+ \/\* #{Regexp.escape(target_name)} \*\/ = \{(?<body>.*?)^\s*\};/m
  )
  abort "macOS target #{target_name.inspect} not found" unless target

  configuration_list_id = target[:body][
    /buildConfigurationList = ([0-9A-F]+) \/\* Build configuration list for PBXNativeTarget "#{Regexp.escape(target_name)}" \*\//,
    1
  ]
  abort "Configuration list for #{target_name.inspect} not found" unless configuration_list_id

  configuration_list = configuration_lists.match(
    /^\s*#{Regexp.escape(configuration_list_id)} \/\*.*?\*\/ = \{(?<body>.*?)^\s*\};/m
  )
  abort "Configuration list block #{configuration_list_id} not found" unless configuration_list

  configuration_ids_match = configuration_list[:body].match(
    /buildConfigurations = \((?<ids>.*?)\);/m
  )
  configuration_ids = configuration_ids_match&.[](:ids)
    &.scan(/^\s*([0-9A-F]+) \/\*/)&.flatten

  unless configuration_ids&.length == 3
    abort "Expected 3 configurations for #{target_name}, found #{configuration_ids&.length || 0}"
  end

  configuration_ids.each do |configuration_id|
    block_pattern = /^\s*#{Regexp.escape(configuration_id)} \/\*.*?\*\/ = \{.*?^\s*\};/m
    block = updated[block_pattern]
    abort "Configuration #{configuration_id} not found" unless block

    marketing_matches = block.scan(/^\s*MARKETING_VERSION = [^;]+;/)
    unless marketing_matches.length == 1
      abort "Expected one MARKETING_VERSION in #{configuration_id}, found #{marketing_matches.length}"
    end

    replacement = block.sub(
      /^(\s*MARKETING_VERSION = )[^;]+;/,
      "\\1#{version};"
    )

    if build_number
      build_matches = replacement.scan(/^\s*CURRENT_PROJECT_VERSION = [^;]+;/)
      unless build_matches.length == 1
        abort "Expected one CURRENT_PROJECT_VERSION in #{configuration_id}, found #{build_matches.length}"
      end
      replacement = replacement.sub(
        /^(\s*CURRENT_PROJECT_VERSION = )[^;]+;/,
        "\\1#{build_number};"
      )
    end

    updated.sub!(block) { replacement }
    total_configs += 1
  end
end

File.binwrite(project_path, updated)
build_note = build_number ? " (build #{build_number})" : ""
puts "Set macOS targets (#{target_names.join(', ')}) marketing version to #{version}#{build_note} in #{total_configs} configurations."
