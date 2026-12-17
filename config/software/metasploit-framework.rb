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
    msys64_dir = "#{install_dir}/embedded/msys64"
    bundle_env.keys.select { |k| k =~ /\Apath\Z/i }.each do |path_key|
      bundle_env[path_key] = "#{msys64_dir}/ucrt64/bin#{File::PATH_SEPARATOR}#{msys64_dir}/usr/bin#{File::PATH_SEPARATOR}#{bundle_env[path_key]}"
    end

  end
  # Across several Windows CI runs, bigdecimal (both the Ruby-bundled 4.0.1
  # and Gemfile.lock's pinned 4.1.1), json, byebug, and libyajl2 have each
  # independently been the first native extension to fail. bigdecimal/ffi/
  # json have failed in mkmf's own have_devel? compiler sanity check; byebug/
  # libyajl2 have gotten past that and failed instead in the real `make`
  # compiling their C sources. Serializing both bundler's own gem-level
  # installs and each gem's internal `make` (see bundle_env[MAKE] above) and
  # retrying have_devel?'s post-link stat for up to 30s each ruled out
  # parallel-compilation contention and a stat race as the cause - the link
  # genuinely never produces a usable conftest.exe. Dump the real mkmf.log
  # (its command/output never otherwise reach CI output) and a direct
  # re-run of the exact failing link command captured via IO.popen (see
  # the mkmf.rb patch below) to finally see gcc/ld's real diagnostic
  # instead of guessing further.
  block "bundle install, dumping mkmf.log on failure" do
    if windows?
      # mkmf's compiler sanity check (have_devel?) links a tiny conftest.exe
      # via gcc, then checks File.executable? on it. Retrying that stat for
      # up to 30s never found the file executable even once, ruling out a
      # transient race - the link is genuinely never producing a usable
      # conftest.exe. mkmf.log never shows a real compiler error for this
      # because xsystem's non-:werror path (what try_do uses) runs the
      # command via a bare `system(env, *command)` and never captures its
      # output anywhere - "no error shown" never meant "no error happened".
      # Patch the embedded Ruby's actual mkmf.rb (rather than loading a
      # patch via RUBYOPT, which Bundler/RubyGems strips before spawning
      # extconf.rb subprocesses) to, only when try_link0 fails, redo the
      # exact same link command through IO.popen with stderr merged so we
      # finally see what gcc/ld actually say.
      mkmf_path = "#{install_dir}/embedded/lib/ruby/#{ruby_abi_version}/mkmf.rb"
      patch_marker = "try_link0_without_diag"
      unless File.read(mkmf_path).include?(patch_marker)
        File.open(mkmf_path, "a") do |f|
          f.write(<<~RUBY)

            module MakeMakefile
              alias_method :#{patch_marker}, :try_link0

              def try_link0(src, opt = "", ldflags: "", **kwargs, &b)
                result = #{patch_marker}(src, opt, ldflags: ldflags, **kwargs, &b)
                return result if result

                exe = CONFTEST + $EXEEXT
                log = File.open(#{"#{install_dir}/embedded/_mkmf_link_diag.log".inspect}, "a")
                log.puts("\#{Time.now} pid=\#{Process.pid} try_link0 failed; exe exists=\#{File.exist?(exe)} executable=\#{File.executable?(exe)}")
                begin
                  gcc = RbConfig::CONFIG["CC"]
                  ver_out = IO.popen([gcc, "--version"], err: [:child, :out], &:read)
                  log.puts("\#{Time.now} sanity `\#{gcc} --version` status=\#{$?.inspect} output=\#{ver_out.inspect}")

                  create_tmpsrc(src, &b)
                  log.puts("\#{Time.now} wrote \#{conftest_source} exists=\#{File.exist?(conftest_source)} size=\#{File.exist?(conftest_source) ? File.size(conftest_source) : nil} content=\#{File.exist?(conftest_source) ? File.read(conftest_source).inspect : nil}")

                  env, cmd = expand_command(link_command(ldflags, opt))
                  log.puts("\#{Time.now} cmd=\#{cmd.inspect}")
                  log.puts("\#{Time.now} cwd=\#{Dir.pwd} libruby=\#{Dir.glob(#{"#{install_dir}/embedded/lib/*ruby*".inspect}).inspect}")

                  output = IO.popen(env, cmd, err: [:child, :out], &:read)
                  log.puts("\#{Time.now} direct re-run (string cmd): status=\#{$?.inspect} output=\#{output.inspect}")
                  log.puts("\#{Time.now} exe exists after string re-run=\#{File.exist?(exe)} executable=\#{File.executable?(exe)}")

                  argv = cmd.split(" ")
                  output2 = IO.popen(env, argv, err: [:child, :out], &:read)
                  log.puts("\#{Time.now} direct re-run (argv array): status=\#{$?.inspect} output=\#{output2.inspect}")
                  log.puts("\#{Time.now} exe exists after argv re-run=\#{File.exist?(exe)} executable=\#{File.executable?(exe)}")
                rescue StandardError => e
                  log.puts("\#{Time.now} direct re-run raised \#{e.class}: \#{e.message}\\n\#{e.backtrace&.first(5)&.join("\\n")}")
                ensure
                  log.close
                end
                result
              end
            end
          RUBY
        end
      end
    end

    bundle_bin = embedded_bin("bundle")
    bundle_jobs = windows? ? 1 : 4
    cmd = shellout("#{bundle_bin} install --jobs=#{bundle_jobs} --verbose", env: bundle_env, returns: [0, 5])
    puts cmd.stdout
    puts cmd.stderr
    link_diag_log = "#{install_dir}/embedded/_mkmf_link_diag.log"
    if File.exist?(link_diag_log)
      puts "==== #{link_diag_log} ===="
      puts File.read(link_diag_log)
    end
    if cmd.exitstatus != 0
      Dir.glob("#{install_dir}/embedded/lib/ruby/gems/*/extensions/*/*/*/mkmf.log").each do |mkmf_log|
        puts "==== #{mkmf_log} ===="
        puts File.read(mkmf_log)
      end
      raise "bundle install failed with exit status #{cmd.exitstatus}"
    end
  end

  if windows?
    # Copy required runtime DLLs from MSYS2 ucrt64 to embedded/bin.
    # Native gems (nokogiri, eventmachine, etc.) link against MSYS2's ucrt64
    # libraries during bundle install. These DLLs must be available at runtime.
    # We copy them to embedded/bin (which is in PATH) before deleting msys64.
    msys_ucrt64_bin = "#{install_dir}/embedded/msys64/ucrt64/bin"
    block "Copy MSYS2 runtime DLLs to embedded/bin" do
      # Use the OpenSSL 3 pair that linked the Bundler gem, not PostgreSQL's older pair.
      required_dlls = %w[
        libcrypto-3-x64.dll
        libssl-3-x64.dll
        libxml2-2.dll
        libiconv-2.dll
        liblzma-5.dll
        zlib1.dll
        libintl-8.dll
      ]
      missing = []
      required_dlls.each do |dll|
        src = File.join(msys_ucrt64_bin, dll)
        if File.exist?(src)
          FileUtils.cp(src, "#{install_dir}/embedded/bin/#{dll}")
        else
          missing << src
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
