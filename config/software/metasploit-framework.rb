name "metasploit-framework"

# Detect a local checkout of metasploit-framework at '../metasploit-framework' - i.e. for the scenario of:
# - c:/temp/metasploit-omnibus
# - c:/temp/metasploit-framework (A local checkout of framework to use during the build process)
# but try and use 'C:/metasploit-framework' - as that's the metasploit-omnibus artifacts output directory
def has_windows_metasploit_framework_repo?
  windows? && File.exist?('../metasploit-framework') && File.expand_path(File.join(Dir.pwd, "..", "metasploit-framework")) != "c:/metasploit-framework"
end

# Copies DLLs matching the given glob patterns from MSYS2's ucrt64/bin into
# embedded/bin, overwriting whatever's already there - e.g. PostgreSQL
# ships its own, older copies of some of these same DLLs (see the two
# call sites below).
#
# Matched by glob rather than exact filename: MSYS2's ucrt64 repo is a
# rolling mirror that bumps DLL soname suffixes as packages get rebuilt
# upstream (e.g. OpenSSL's libssl-3-x64.dll vs libssl-4-x64.dll), so a
# pinned exact name would silently go stale.
#
# A lambda, not `def`: the call sites below run inside `block do ... end`,
# where `self` is an Omnibus::Builder instance, so a `def` here would
# define the method on this file's Software instance instead - invisible
# from the block. A lambda in a local variable is a closure and stays
# reachable regardless of what `self` is.
copy_msys2_runtime_dlls = lambda do |install_dir, dll_globs|
  msys_ucrt64_bin = "#{install_dir}/embedded/msys64/ucrt64/bin"
  missing = []
  dll_globs.each do |pattern|
    matches = Dir.glob(File.join(msys_ucrt64_bin, pattern))
    if matches.empty?
      missing << File.join(msys_ucrt64_bin, pattern)
    else
      matches.each { |src| FileUtils.cp(src, "#{install_dir}/embedded/bin/#{File.basename(src)}") }
    end
  end
  raise "MSYS2 runtime DLLs not found:\n  #{missing.join("\n  ")}" if missing.any?
end

if linux? && File.exist?("/metasploit-framework")
  # supply current version of metasploit-framework at root of filesystem
  source path: "/metasploit-framework"
elsif has_windows_metasploit_framework_repo?
  # supply current version of metasploit-framework relative to the current directory
  source path: "../metasploit-framework"
else
  source git: "https://github.com/rapid7/metasploit-framework.git"
  default_version "master"
end

dependency "cacerts"
dependency "bundler"
dependency "pcaprub"
if windows?
  dependency "postgresql-windows"
else
  dependency "liblzma"
  dependency "libxslt"
  dependency "ruby"
  dependency "postgresql"
end

ruby_abi_version = "3.4.0"
# This depends on extra system libraries on OS X
whitelist_file "#{install_dir}//embedded/framework/data/isight.bundle"

# Files in this path are currently attached to exploits and do not need to pass system-specific omnibus health checks
whitelist_file "#{install_dir}/embedded/framework/data/exploits/.*"
whitelist_file "#{install_dir}//embedded/framework/data/exploits/.*"

# This depends on Openssl 3.x
whitelist_file "#{install_dir}/embedded/lib/ruby/gems/#{ruby_abi_version}/gems/metasploit-payloads.*"

# Also whitelist mettle
whitelist_file "#{install_dir}//embedded/lib/ruby/gems/#{ruby_abi_version}/gems/metasploit_payloads.*"

# Also whitelist sqlite deps too as libz is provided just not first on path
whitelist_file "#{install_dir}/embedded/lib/ruby/gems/#{ruby_abi_version}/gems/sqlite3-.*"
whitelist_file "#{install_dir}//embedded/lib/ruby/gems/#{ruby_abi_version}/.*/sqlite3.*"

build do
  patch_env = with_standard_compiler_flags(with_embedded_path)
  block 'Patch Gem dependencies' do
    # Skipping gem dependencies
    ['metasploit-framework.gemspec', 'Gemfile', 'Gemfile.lock'].each do |gemfile|
      # Remove problematic linux dependencies that require newer GCC versions that aren't currently supported on CI build envs
      skipped_dependencies = [
        'ruby-prof',
        'memory_profiler',
        'license_finder',
      ]
      replacements = {
        'stringio (= 3.1.1)' => 'stringio (= 3.1.2)',
        'stringio (3.1.1)' => 'stringio (3.1.2)',
        "spec.add_runtime_dependency 'stringio', '3.1.1'" => "spec.add_runtime_dependency 'stringio', '3.1.2'"
      }
      # Remove problematic dependencies for Windows; Fiddle will need to be re-added in a future build for Ruby 3.3 support
      if windows?
        skipped_dependencies += [
          'ffi (< 1.17.0)',
          'ffi (1.16.3)',
          "spec.add_runtime_dependency 'ffi', '< 1.17.0'",
          'fiddle',
          'packetfu',
          'pcaprub'
        ]
      end

      file_path = File.join(project_dir, gemfile)
      old_file = File.binread(file_path)
      lines = old_file.lines(chomp: true)

      # For Gemfile.lock, we need to remove entire source blocks (GIT/PATH) that
      # contain skipped gems, and individual lines from other sections
      if gemfile == 'Gemfile.lock'
        blocks = old_file.split(/\r?\n\r?\n/)
        new_content = blocks.filter_map do |block|
          if block.start_with?('GIT', 'PATH')
            # Drop entire source block if it contains a skipped gem
            next nil if skipped_dependencies.any? { |dep| block.include?(dep) }
            block
          else
            # Line-level filtering for DEPENDENCIES, GEM specs, etc.
            filtered = block.lines(chomp: true).reject do |line|
              skipped_dependencies.any? { |dep| line.include?(dep) }
            end.join("\n")
            filtered.empty? ? nil : filtered
          end
        end.join("\n\n")
      else
        new_content = lines.reject do |line|
          skipped_dependencies.any? { |dep| line.include?(dep) }
        end.join("\n")
      end
      replacements.each { |old, new| new_content = new_content.gsub(old, new) }

      File.open(file_path, 'wb') { |f| f.puts(new_content) }
    end
  end
  framework_dir = "#{install_dir}/embedded/framework"
  copy project_dir, framework_dir

  erb source: 'omnibus-runtime.rb',
      dest: "#{framework_dir}/config/omnibus-runtime.rb",
      mode: 0644,
      vars: {}

  block 'Configure packaged Rails runtime' do
    File.open(File.join(framework_dir, 'config/application.rb'), 'a') do |file|
      file.puts "\nrequire_relative 'omnibus-runtime'"
    end
  end

  major, minor, patch = Omnibus::BuildVersion.semver.split('.')

  erb source: 'version.yml.erb',
      dest: "#{install_dir}/embedded/framework/version.yml",
      mode: 0644,
      vars: {
        major: major,
        minor: minor,
        patch: patch,
        git_hash: `git ls-remote #{source[:git]} HEAD`.strip.split(' ')[0],
        date: Time.new.strftime("%Y%m%d")
      }

  erb source: 'msfdb.erb',
      dest: "#{install_dir}/embedded/framework/msfdb",
      mode: 0755,
      vars: { install_dir: install_dir }

  block "Give precedence to msfdb if found in '#{project_dir}'" do
    if File.exist?("#{project_dir}/msfdb")
      # install msfdb found in metasploit-framework
      FileUtils.cp("#{project_dir}/msfdb", "#{install_dir}/embedded/framework/")
    end
  end

  env = with_standard_compiler_flags(with_embedded_path)
  env['SSL_CERT_FILE'] = "#{install_dir}/embedded/ssl/cert.pem"
  unless windows?
    erb source: 'msfdb-kali.erb',
        dest: "#{install_dir}/embedded/framework/msfdb-kali",
        mode: 0755,
        vars: { install_dir: install_dir }
  end

  bundle "version", env: env
  bundle "config set force_ruby_platform true", env: env
  if windows?
    # The openssl gem's extconf.rb checks dir_config unconditionally -
    # point it at where ruby-windows-devkit.rb copies MSYS2's openssl
    # headers/import libs.
    bundle "config set build.openssl --with-openssl-dir=#{install_dir}/embedded", env: env
    # Build nokogiri against MSYS2's own libxml2/libxslt/zlib/libiconv
    # (installed, and copied into embedded/{include,lib}, by
    # ruby-windows-devkit.rb) instead of its vendored mini_portile2
    # build of the same libraries.
    bundle "config set build.nokogiri --use-system-libraries", env: env
  end
  bundle_env = with_standard_compiler_flags(with_embedded_path)
  # Limit make parallelism on macOS to avoid a mini_portile2 race condition where
  # parallel make subprocesses collide creating the sqlite3 ports directory during
  # native extension compilation (Error 71: EEXIST).
  bundle_env['MAKE'] = mac_os_x? ? 'make' : 'make -j4'
  bundle_env['BUNDLE_FORCE_RUBY_PLATFORM'] = 'true'
  if windows?
    # Gemfile.lock pins bigdecimal/json versions newer than the ones bundled
    # with this Ruby, so bundler actually compiles their native extensions
    # here - the first point in the build that needs a working compiler via
    # the embedded Ruby. mkmf only finds gcc/make if msys64's bin dirs are on
    # PATH, which normally requires `ridk enable` in the *same* process; we
    # never call that, so add them to this command's PATH directly instead.
    msys64_dir = "#{install_dir}/embedded/msys64"
    bundle_env.keys.select { |k| k =~ /\Apath\Z/i }.each do |path_key|
      bundle_env[path_key] = "#{msys64_dir}/ucrt64/bin#{File::PATH_SEPARATOR}#{msys64_dir}/usr/bin#{File::PATH_SEPARATOR}#{bundle_env[path_key]}"
    end
    # So pkg-config (invoked by nokogiri's --use-system-libraries extconf)
    # can also find MSYS2's libxml2/libxslt/zlib/libiconv .pc files, on
    # top of the embedded/lib/pkgconfig with_standard_compiler_flags already set.
    bundle_env['PKG_CONFIG_PATH'] = "#{msys64_dir}/ucrt64/lib/pkgconfig#{File::PATH_SEPARATOR}#{bundle_env['PKG_CONFIG_PATH']}"

    # `postgresql-windows`'s own build step (which runs before this one)
    # copies its entire bundled bin/ dir - including its own
    # libwinpthread-1.dll/libzstd.dll - into embedded/bin. RubyInstaller's
    # "ruby_installer/runtime" gem (loaded in every nested Ruby process
    # bundler spawns to run each gem's extconf.rb) rewrites PATH to put
    # embedded/bin *ahead of* embedded/msys64/ucrt64/bin. cc1.exe (gcc's
    # compiler core) has no directory of its own on that search path, so
    # it resolves libwinpthread-1.dll/libzstd.dll via PATH - finding
    # PostgreSQL's copies first. If those happen to be missing an export
    # the installed gcc's cc1.exe needs, cc1.exe crashes with
    # STATUS_ENTRYPOINT_NOT_FOUND on every compile.
    #
    # Overwrite PostgreSQL's copies with MSYS2's own matching ones before
    # bundle install ever runs, so the compiler's own runtime dependencies
    # are correct regardless of which directory ends up first on PATH.
    # Mirrors the copy done further below for the packaged runtime's own
    # DLLs, just earlier - gems like nokogiri/eventmachine would hit the
    # same shadowing problem once they link, after bundle install.
    block "Copy MSYS2 runtime DLLs to embedded/bin (pre bundle install)" do
      copy_msys2_runtime_dlls.call(install_dir, %w[libwinpthread-*.dll libzstd.dll])
    end
  end
  # Across several Windows CI runs, bigdecimal (both the Ruby-bundled 4.0.1
  # and Gemfile.lock's pinned 4.1.1), json, byebug, and libyajl2 have each
  # independently been the first native extension to fail - including with
  # gem installation fully serialized (--jobs=1), ruling out a build race
  # between gems. That points at mkmf's own compiler sanity check
  # (have_devel?, a plain compile+link with no special flags) intermittently
  # failing in a fresh ruby.exe subprocess, not a deterministic bug in any
  # one gem's extconf.rb. Rely on Omnibus's own build_retries (see
  # omnibus.rb) to retry the whole bundle install on failure instead of
  # continuing to chase an exact cause for what looks like CI-environment
  # flakiness (e.g. antivirus scanning interfering with conftest.exe).
  bundle "install --jobs=4 --verbose", env: bundle_env

  if windows?
    # Copy required runtime DLLs from MSYS2 ucrt64 to embedded/bin.
    # Native gems (nokogiri, eventmachine, etc.) link against MSYS2's ucrt64
    # libraries during bundle install. These DLLs must be available at runtime.
    # We copy them to embedded/bin (which is in PATH) before deleting msys64.
    block "Copy MSYS2 runtime DLLs to embedded/bin" do
      # Use MSYS2's own copies, not PostgreSQL's older bundled pair, for
      # anything PostgreSQL also ships (libwinpthread/libzstd). libxslt/
      # libexslt/libcharset are here because nokogiri links against
      # system libxml2/libxslt (see ruby-windows-devkit.rb) rather than
      # building its own.
      copy_msys2_runtime_dlls.call(install_dir, %w[
        libcrypto-*-x64.dll
        libssl-*-x64.dll
        libxml2-*.dll
        libxslt-*.dll
        libexslt-*.dll
        libiconv-*.dll
        libcharset-*.dll
        liblzma-*.dll
        zlib1.dll
        libintl-*.dll
        libwinpthread-*.dll
        libzstd.dll
      ])
    end

    # Patch the pg gem's postgresql_lib_path.rb to disable add_dll_directory.
    # The pg gem bakes in the compile-time absolute path to libpq which may not
    # exist at runtime if the MSI installs to a different drive. Setting the path
    # to false makes pg skip add_dll_directory and rely on the system PATH instead,
    # where libpq.dll is available via embedded/bin.
    block "Patch pg gem DLL path" do
      pg_lib_path_file = Dir.glob("#{install_dir}/embedded/lib/ruby/gems/*/gems/pg-*/lib/pg/postgresql_lib_path.rb").first
      if pg_lib_path_file
        File.write(pg_lib_path_file, "module PG; POSTGRESQL_LIB_PATH = false; end\n")
      end
    end

    delete "#{install_dir}/embedded/msys64"
  end
  copy "#{project_dir}/Gemfile.lock", "#{install_dir}/embedded/framework/Gemfile.lock"

  # Darwin needs extra tweaks to library files to work relatively.
  #
  # We need to replace all hard coded `/opt/metasploit-framework` load commands in library files, such as:
  #
  #    $ otool -L ./embedded/lib/ruby/gems/2.6.0/gems/eventmachine-1.2.7/lib/rubyeventmachine.bundle
  #    ./embedded/lib/ruby/gems/2.6.0/gems/eventmachine-1.2.7/lib/rubyeventmachine.bundle:
  #      @executable_path/../lib/libruby.2.6.dylib (compatibility version 2.6.0, current version 2.6.6)
  #      /opt/metasploit-framework/embedded/lib/libssl.1.1.dylib (compatibility version 1.1.0, current version 1.1.0)
  #      /opt/metasploit-framework/embedded/lib/libcrypto.1.1.dylib (compatibility version 1.1.0, current version 1.1.0)
  #      /usr/lib/libc++.1.dylib (compatibility version 1.0.0, current version 120.1.0)
  #      /usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1226.10.1)
  #
  # To instead use relative paths:
  #      @executable_path/../lib/libcrypto.1.1.dylib
  #
  # Full context: https://github.com/rapid7/metasploit-omnibus/pull/127#issuecomment-632842474
  if mac_os_x?
    block do
      absolute_lib_path = "#{install_dir}/embedded/lib"
      relative_lib_path = "@executable_path/../lib"

      macho_files = shellout("find #{project.install_dir}/embedded/{bin,lib} -type f | xargs file | grep Mach-O | awk -F: '{print $1}'").stdout.lines.map(&:strip)
      macho_files.each do |file|
        next if file.end_with?(".a")

        # The first line from otools is the file name. For a valid Mach-O file this will only contain the name:
        #
        #   bin/ruby:
        #      ... load commands...
        #
        # If there's an error, this will be found at the end:
        #
        #   /opt/metasploit-framework/embedded/lib/postgresql/pgxs/config/install-sh: is not an object file
        #
        # Followed by the required load commands
        file_header, *load_commands = shellout("otool -L '#{file}' 2>&1").stdout.lines.map(&:strip)
        # Similar to the output of `-L`, the first line will be the file, followed by the dylib_id
        _file_header, dylib_id = shellout("otool -D '#{file}' 2>&1").stdout.lines.map(&:strip)

        unless file_header.include?(":")
          raise "Expected file header output of otools to contain a ':', but instead found: '#{file_header}'"
        end

        # Handling the LC_ID_DYLIB load command
        unless dylib_id.nil?
          new_relative_id = dylib_id.gsub(/^#{absolute_lib_path}/, relative_lib_path)
          command("install_name_tool -id '#{new_relative_id}' '#{file}'")
        end

        # Handling load commands that import libraries, note that the LC_ID_DYLIB may be part of this list.
        # However, install_name_tool will ignore the `-change` command safely.
        load_commands.each do |load_command|
          next unless load_command.start_with?(absolute_lib_path)

          if (match = load_command.match(/^(?<old_path>.*) (?<version_notes>\(.*\))$/))
            old_absolute_path = match[:old_path]
            new_relative_path = old_absolute_path.gsub(/^#{absolute_lib_path}/, relative_lib_path)
            command("install_name_tool -change '#{old_absolute_path}' '#{new_relative_path}' '#{file}'")
          else
            raise "Could not successfully patch load_command for relative dynamic linking for dependency '#{file}'"
          end
        end
      end
    end
  end

  # Workaround for a Windows bug with chef r7_9.0.23_custom that allows the `.git` folders through
  # into the final build result, leading to the .exe being an extra 1gb in size
  block do
    self.project.exclusions.each do |exclusion|
      Pathname(install_dir).glob(exclusion).each(&:rmtree)
    end
  end
end
