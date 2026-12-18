name "metasploit-framework"

# Detect a local checkout of metasploit-framework at '../metasploit-framework' - i.e. for the scenario of:
# - c:/temp/metasploit-omnibus
# - c:/temp/metasploit-framework (A local checkout of framework to use during the build process)
# but try and use 'C:/metasploit-framework' - as that's the metasploit-omnibus artifacts output directory
def has_windows_metasploit_framework_repo?
  windows? && File.exist?('../metasploit-framework') && File.expand_path(File.join(Dir.pwd, "..", "metasploit-framework")) != "c:/metasploit-framework"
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
    # Bypass whatever is preventing the openssl gem's extconf.rb from
    # picking up embedded/include/openssl/ssl.h via CFLAGS alone (that
    # header demonstrably exists there - see ruby-windows-devkit.rb -
    # yet the gem's own mkmf checks still report it missing). dir_config
    # is the official, first-checked mechanism in extconf.rb for this
    # exact purpose, independent of CFLAGS/LDFLAGS inheritance.
    bundle "config set build.openssl --with-openssl-dir=#{install_dir}/embedded", env: env
    # nokogiri's vendored libxml2 build (via mini_portile2) fails to link
    # its bundled xmllint.exe against WinLibs' gcc with a CRT-mismatch
    # ("undefined reference to '__native_startup_state'" etc from crt2.o) -
    # use MSYS2's own libxml2/libxslt/zlib/libiconv instead of building
    # vendored copies (see ruby-windows-devkit.rb for the packages/headers).
    bundle "config set build.nokogiri --use-system-libraries", env: env
  end
  bundle_env = with_standard_compiler_flags(with_embedded_path)
  # Limit make parallelism on macOS to avoid a mini_portile2 race condition where
  # parallel make subprocesses collide creating the sqlite3 ports directory during
  # native extension compilation (Error 71: EEXIST). Limit it on Windows too -
  # byebug's own Makefile (3 .c files) run under `make -j4` has failed with
  # make reporting "Error 1" on 2 of the 3 compiles with zero gcc diagnostic
  # output in between, the same "the command silently didn't produce its
  # output" signature as mkmf's have_devel? check losing its post-link stat
  # race. A previous --jobs=1 test only serialized bundler's own gem-level
  # installs; make's internal -j4 was never actually reduced, so parallel
  # compilation within a single gem's extconf-generated Makefile was never
  # ruled out as a contributor.
  bundle_env['MAKE'] = mac_os_x? ? 'make' : (windows? ? 'make -j1' : 'make -j4')
  bundle_env['BUNDLE_FORCE_RUBY_PLATFORM'] = 'true'
  if windows?
    # Gemfile.lock pins bigdecimal/json versions newer than the ones bundled
    # with this Ruby, so bundler actually compiles their native extensions
    # here - the first point in the build that needs a working compiler via
    # the embedded Ruby. mkmf only finds gcc/make if msys64's bin dirs are on
    # PATH, which normally requires `ridk enable` in the *same* process; we
    # never call that, so add them to this command's PATH directly instead.
    #
    # Put WinLibs' GCC 13.2.0 (installed by ruby-windows-devkit.rb) ahead of
    # MSYS2's own ucrt64/bin: MSYS2's current gcc (16.2.0) crashes cc1.exe
    # with STATUS_ENTRYPOINT_NOT_FOUND on every invocation on this runner -
    # confirmed as a gcc-version-specific regression (the last known-good
    # build used gcc 14.2.0; WinLibs' matched, self-contained 13.2.0 build
    # compiles successfully where MSYS2's current one doesn't). mkmf finds
    # the compiler via a bare "gcc" on PATH, not an absolute path, so PATH
    # order alone determines which one actually gets used.
    #
    # Also strip any other mingw/ucrt64-looking bin dir already on PATH
    # (e.g. Git for Windows bundles its own ucrt64/usr bin dirs) rather than
    # just prepending ours in front of them: cc1.exe's own runtime DLLs
    # (libwinpthread, libisl, etc) live in ucrt64/bin alongside gcc.exe, but
    # cc1.exe itself lives one level deeper and has no directory of its own
    # on the search path, so it falls through to PATH to resolve them - a
    # same-named but incompatible DLL earlier on PATH causes cc1.exe to
    # crash with STATUS_ENTRYPOINT_NOT_FOUND (a documented MSYS2/mingw-w64
    # failure mode, see msys2/MINGW-packages#24355).
    #
    # Putting winlibs_bin first here isn't enough on its own: the
    # "ruby_installer/runtime" gem bundled with this Ruby auto-loads in
    # *every* nested Ruby process (including the one bundler spawns to run
    # each gem's extconf.rb) and unconditionally re-prepends its own
    # "ruby_bin;mingw_bin;msys_bin" (backslash-joined) to ENV['PATH'] -
    # unless that exact literal string is already present somewhere in
    # PATH (see oneclick/rubyinstaller2's msys2_installation.rb,
    # #enable_msys_apps: `if (path=vars.delete("PATH")) &&
    # !ENV['PATH'].include?(path)`). Our own forward-slash entries never
    # matched that check, so it kept winning and putting MSYS2's ucrt64
    # ahead of winlibs_bin regardless of how we ordered things. Include
    # that exact backslash-joined substring further down PATH so the
    # check finds it and skips the override, leaving our ordering intact.
    msys64_dir = "#{install_dir}/embedded/msys64"
    winlibs_bin = "#{install_dir}/embedded/winlibs-gcc/mingw64/bin"
    ruby_installer_runtime_marker = [
      "#{install_dir}/embedded/bin",
      "#{msys64_dir}/ucrt64/bin",
      "#{msys64_dir}/usr/bin",
    ].join(";").gsub("/", "\\")
    bundle_env.keys.select { |k| k =~ /\Apath\Z/i }.each do |path_key|
      other_dirs = bundle_env[path_key].split(File::PATH_SEPARATOR).reject do |dir|
        dir =~ /[\/\\](ucrt64|mingw64|mingw32|usr)[\/\\]bin\z/i
      end
      bundle_env[path_key] = ([
        winlibs_bin,
        ruby_installer_runtime_marker,
      ] + other_dirs).join(File::PATH_SEPARATOR)
    end
    # So pkg-config (invoked by nokogiri's --use-system-libraries extconf)
    # finds MSYS2's libxml2/libxslt/zlib/libiconv .pc files.
    bundle_env['PKG_CONFIG_PATH'] = "#{msys64_dir}/ucrt64/lib/pkgconfig"
  end
  block "bundle install, dumping mkmf.log on failure" do
    bundle_bin = embedded_bin("bundle")
    begin
      cmd = shellout!("#{bundle_bin} install --jobs=4 --verbose", env: bundle_env)
      puts cmd.stdout
      puts cmd.stderr
    rescue Omnibus::CommandFailed
      Dir.glob("#{install_dir}/embedded/lib/ruby/gems/*/extensions/*/*/*/mkmf.log").each do |mkmf_log|
        puts "==== #{mkmf_log} ===="
        puts File.read(mkmf_log)
      end
      raise
    end
  end

  if windows?
    # Copy required runtime DLLs from MSYS2 ucrt64 to embedded/bin.
    # Native gems (nokogiri, eventmachine, etc.) link against MSYS2's ucrt64
    # libraries during bundle install. These DLLs must be available at runtime.
    # We copy them to embedded/bin (which is in PATH) before deleting msys64.
    msys_ucrt64_bin = "#{install_dir}/embedded/msys64/ucrt64/bin"
    block "Copy MSYS2 runtime DLLs to embedded/bin" do
      # Match by library stem rather than exact filename - MSYS2's rolling
      # ucrt64 repo bumps DLL soname suffixes over time (e.g. openssl's
      # libssl-3-x64.dll became libssl-4-x64.dll, and libxml2-2.dll became
      # libxml2-16.dll, between earlier commits on this branch and now), so
      # a hardcoded exact name silently goes stale. libxslt/libexslt are
      # new here since nokogiri now links against system libxml2/libxslt
      # (see ruby-windows-devkit.rb) instead of building its own.
      required_dll_globs = %w[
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
      ]
      missing = []
      required_dll_globs.each do |pattern|
        matches = Dir.glob(File.join(msys_ucrt64_bin, pattern))
        if matches.empty?
          missing << pattern
        else
          matches.each { |src| FileUtils.cp(src, "#{install_dir}/embedded/bin/#{File.basename(src)}") }
        end
      end
      raise "MSYS2 runtime DLLs not found:\n  #{missing.join("\n  ")}" if missing.any?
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
