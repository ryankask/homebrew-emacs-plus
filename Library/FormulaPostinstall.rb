# frozen_string_literal: true

# FormulaPostinstall - Shared post-install logic for the emacs-plus formulas
#
# Every emacs-plus@N formula used to carry a `post_install` method with the
# same handful of steps. Homebrew 7 deprecated that method in favour of
# `post_install_steps`, a fixed list of literal steps, so the Ruby lives here
# and the formulas run it through scripts/formula-postinstall as a `run`
# step. It handles:
#
# 1. Registering the Emacs info manuals in share/info/emacs/dir
# 2. The Emacs.app/Contents/native-lisp link (Emacs 28 and 29 with native-comp)
# 3. Re-applying the custom icon from build.yml (Emacs 30 and later)
# 4. Re-signing Emacs.app and Emacs Client.app (issue #742)
# 5. Recording the host macOS SDK for Emacs 32 native compilation
#
# Each formula enables the steps it needs. Existing app bundles are
# always re-signed.
#
# ctx provides system_command(cmd, args:); the formulas run this module
# through scripts/formula-postinstall, which supplies a shell-backed one that
# raises CommandError on failure, the way Formula#system used to.

require 'fileutils'
require 'open3'
require 'tmpdir'
require_relative 'BuildConfig'
require_relative 'IconApplier'

module FormulaPostinstall
  class CommandError < StandardError; end

  class << self
    def run(ctx, prefix:, version: nil, opt_prefix: nil,
            install_info: false, apply_icon: false, link_native_lisp: false, link_macos_sdk: false)
      prefix = prefix.to_s
      emacs_app = File.join(prefix, 'Emacs.app')
      client_app = File.join(prefix, 'Emacs Client.app')

      register_info_files(ctx, File.join(prefix, 'share/info/emacs')) if install_info
      link_native_lisp(opt_prefix.to_s) if link_native_lisp
      IconApplier.apply(emacs_app, client_app, version: version) if apply_icon

      resign(ctx, emacs_app, 'Emacs.app') if File.exist?(emacs_app)
      resign(ctx, client_app, 'Emacs Client.app') if File.exist?(client_app)
      record_macos_sdk(prefix) if link_macos_sdk && RUBY_PLATFORM.include?('darwin')
    end

    private

    def selected_macos_sdk
      path, status = Open3.capture2({ 'SDKROOT' => nil }, '/usr/bin/xcrun', '--sdk', 'macosx',
                                    '--show-sdk-path', err: File::NULL)
      path.chomp if status.success?
    rescue Errno::ENOENT, Errno::EACCES
      nil
    end

    def record_macos_sdk(prefix)
      sdk = selected_macos_sdk
      unless sdk&.start_with?('/') && File.directory?(sdk)
        warn "Warning: could not determine the macOS SDK for native compilation."
        return
      end

      # Follow in-place Xcode updates when its unversioned SDK selects the same files.
      default_sdk = File.join(File.dirname(sdk), 'MacOSX.sdk')
      sdk = default_sdk if File.identical?(sdk, default_sdk)

      data_dirs = Dir.glob(File.join(prefix, 'share/emacs/[0-9]*/etc/'))
      raise CommandError, "Missing Emacs data directory in #{prefix}" if data_dirs.empty?

      data_dirs.each do |dir|
        Dir.mktmpdir('.emacs-plus-sdk-', dir) do |stage|
          link = File.join(stage, BuildConfig::MACOS_SDK_LINK)
          File.symlink(sdk, link)
          File.rename(link, File.join(dir, BuildConfig::MACOS_SDK_LINK))
        end
      end
    end

    def register_info_files(ctx, info_dir)
      return unless File.directory?(info_dir)

      Dir.glob(File.join(info_dir, '*.info{,.gz}')).sort.each do |info_file|
        ctx.system_command 'install-info', args: ["--info-dir=#{info_dir}", info_file]
      end
    end

    # Emacs 28 and 29 keep the eln cache under lib/emacs/<version>/native-lisp
    # and link it into the app bundle through the opt prefix, so the link
    # keeps pointing at the current version across upgrades. The directory
    # only exists for native-comp builds; without it there is nothing to link.
    def link_native_lisp(opt_prefix)
      emacs_lib = Dir[File.join(opt_prefix, 'lib/emacs/*')].first
      return unless emacs_lib

      native_lisp = File.join(emacs_lib, 'native-lisp')
      return unless File.directory?(native_lisp)

      FileUtils.ln_sf native_lisp, File.join(opt_prefix, 'Emacs.app/Contents/native-lisp')
    end

    def resign(ctx, app, label)
      puts "==> Re-signing #{label} for macOS compatibility..."
      ctx.system_command '/usr/bin/codesign', args: ['--force', '--deep', '--sign', '-', app]
    end
  end
end
