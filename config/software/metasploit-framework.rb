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

    # TEMPORARY diagnostic: the real build's gcc->cc1 handoff fails
    # silently, four process generations deep from this Omnibus-driving
    # Ruby (this process -> embedded "bundle install" -> extconf.rb's own
    # ruby.exe -> gcc.exe -> cc1.exe). Compile the exact same gcc/cc1,
    # with -v, directly from *this* process via shellout - two
    # generations shallower (this process -> gcc.exe -> cc1.exe), using
    # the exact same gcc.exe/cc1.exe binaries the real build uses. If
    # this succeeds while the real nested case keeps failing, that
    # points at process-tree depth/handle inheritance specifically; if
    # it ALSO fails, the problem is with the gcc/cc1 toolchain or this
    # runner's environment itself, unrelated to nesting depth.
    block "standalone gcc/cc1 diagnostic" do
      # cc1 exitstatus=-1073741511 (0xC0000139, STATUS_ENTRYPOINT_NOT_FOUND)
      # from the previous run means a DLL *was* found and loaded, but it's
      # the wrong version - missing an expected exported function. cc1.exe
      # lives in ucrt64/bin/../lib/gcc/.../16.2.0/, a *different* directory
      # from its own runtime DLLs (which live in ucrt64/bin, alongside
      # gcc.exe itself - exactly why gcc.exe is immune to this and cc1.exe
      # isn't: gcc.exe's dependencies are always found via "search the
      # executable's own directory first", cc1.exe's aren't). The previous
      # diagnostic run never set PATH at all, so DLL resolution fell
      # through to whatever's on this runner's ambient PATH by default
      # (e.g. Git for Windows' own bundled ucrt64/bin, also on PATH) -
      # quite possibly a *different, incompatible* copy of the same-named
      # DLL, not actually "this toolchain is broken" in general. Retry
      # with the exact same PATH construction the real bundle_env uses
      # before drawing further conclusions.
      diag_env = {
        "PATH" => "#{msys64_dir}/ucrt64/bin#{File::PATH_SEPARATOR}#{msys64_dir}/usr/bin#{File::PATH_SEPARATOR}#{ENV['PATH']}",
      }

      begin
        gcc_diag_dir = "#{install_dir}/_gcc_standalone_diag"
        FileUtils.mkdir_p(gcc_diag_dir)
        File.write("#{gcc_diag_dir}/conftest.c", "int main(void) { return 0; }\n")
        gcc_diag_cmd = shellout(
          "#{msys64_dir}/ucrt64/bin/gcc.exe -v -save-temps=obj -o conftest.exe conftest.c",
          cwd: gcc_diag_dir,
          env: diag_env,
          returns: (0..255).to_a
        )
        puts "==== standalone gcc/cc1 diagnostic, correct PATH (outer Ruby, shellout) ===="
        puts "exitstatus=#{gcc_diag_cmd.exitstatus}"
        puts gcc_diag_cmd.stdout
        puts gcc_diag_cmd.stderr
        puts "conftest.exe exists? #{File.exist?("#{gcc_diag_dir}/conftest.exe")}"
      rescue StandardError => e
        puts "==== standalone gcc/cc1 diagnostic raised #{e.class}: #{e.message} ===="
      end

      # TEMPORARY diagnostic: invoke cc1.exe directly, bypassing gcc's own
      # wrapper entirely, with the same corrected PATH, to capture cc1's
      # own real exit status/output instead of only ever seeing gcc's
      # generic "exit 1".
      begin
        cc1_path_cmd = shellout(
          "#{msys64_dir}/ucrt64/bin/gcc.exe -print-prog-name=cc1",
          cwd: gcc_diag_dir,
          env: diag_env,
          returns: (0..255).to_a
        )
        cc1_path = cc1_path_cmd.stdout.strip
        puts "==== cc1.exe direct invocation diagnostic, correct PATH ===="
        puts "cc1_path=#{cc1_path.inspect}, exists=#{File.exist?(cc1_path)}"

        cc1_cmd = shellout(
          "\"#{cc1_path}\" -E -quiet -D_REENTRANT conftest.c -o conftest_direct.i",
          cwd: gcc_diag_dir,
          env: diag_env,
          returns: (0..255).to_a
        )
        puts "cc1 exitstatus=#{cc1_cmd.exitstatus}"
        puts "cc1 stdout=#{cc1_cmd.stdout.inspect}"
        puts "cc1 stderr=#{cc1_cmd.stderr.inspect}"
        puts "conftest_direct.i exists? #{File.exist?("#{gcc_diag_dir}/conftest_direct.i")}"
      rescue StandardError => e
        puts "==== cc1.exe direct invocation diagnostic raised #{e.class}: #{e.message} ===="
      end

      # TEMPORARY diagnostic: cc1 exitstatus=-1073741511 (0xC0000139,
      # STATUS_ENTRYPOINT_NOT_FOUND) persisted identically even with the
      # exact same PATH the real build uses - ruling out "just a missing
      # PATH entry in this diagnostic". List exactly which DLLs cc1.exe
      # actually imports (via objdump's PE import table), and where each
      # one would actually resolve from, to find the specific
      # DLL/version mismatch instead of guessing further.
      cc1_dir = nil
      begin
        cc1_dir = File.dirname(cc1_path)
        puts "==== cc1.exe PE import table ===="
        objdump_cmd = shellout(
          "#{msys64_dir}/ucrt64/bin/objdump.exe -p \"#{cc1_path}\"",
          cwd: gcc_diag_dir,
          env: diag_env,
          returns: (0..255).to_a
        )
        dll_names = objdump_cmd.stdout.scan(/DLL Name:\s*(\S+)/i).flatten.uniq
        puts "imported DLLs: #{dll_names.inspect}"

        search_dirs = [cc1_dir, "#{msys64_dir}/ucrt64/bin", "#{msys64_dir}/usr/bin"]
        dll_names.each do |dll|
          locations = search_dirs.select { |d| File.exist?(File.join(d, dll)) }
          puts "#{dll}: found in #{locations.inspect}"
        end

        # Split the import table into one chunk per "DLL Name:" section, and
        # pull out the function names listed under each. Real row format
        # (confirmed from a raw sample, this objdump version):
        #   027244c8  <none>  0008  isl_aff_add_coefficient_si
        # i.e. vma(hex), ordinal(hex OR literal "<none>"), hint(hex), name.
        imports_by_dll = {}
        objdump_cmd.stdout.split(/(?=DLL Name:\s*\S+)/).each do |section|
          m = section.match(/DLL Name:\s*(\S+)/)
          next unless m
          funcs = section.scan(/^\s*[0-9a-fA-F]+\s+\S+\s+[0-9a-fA-F]+\s+([A-Za-z_][\w.]*)\s*$/).flatten
          imports_by_dll[m[1]] = funcs
        end
        puts "parsed import counts per DLL: #{imports_by_dll.transform_values(&:size).inspect}"
      rescue StandardError => e
        puts "==== cc1.exe PE import table diagnostic raised #{e.class}: #{e.message} ===="
      end

      # TEMPORARY diagnostic: find the *exact* missing symbol, rather than
      # just the DLL name - diff cc1.exe's actually-imported function names
      # (per DLL, from the import table above) against what each real,
      # resolved DLL on disk actually exports (via objdump's dynamic
      # export table). Any imported name absent from its own DLL's export
      # list is the precise cause of STATUS_ENTRYPOINT_NOT_FOUND.
      begin
        search_dirs = [cc1_dir, "#{msys64_dir}/ucrt64/bin", "#{msys64_dir}/usr/bin"].compact
        dumped_raw_sample = false
        (imports_by_dll || {}).each do |dll, funcs|
          next if funcs.empty?
          dll_path = search_dirs.map { |d| File.join(d, dll) }.find { |p| File.exist?(p) }
          next unless dll_path # system/ApiSet DLL (KERNEL32, WS2_32, api-ms-win-crt-*) - not file-resolvable, skip

          # PE DLLs expose their export table via objdump -p's "Export Table"
          # section ([Ordinal/Name Pointer] Table rows), not -T (which is an
          # ELF-specific dynamic-symbol-table option).
          export_cmd = shellout(
            "#{msys64_dir}/ucrt64/bin/objdump.exe -p \"#{dll_path}\"",
            cwd: gcc_diag_dir,
            env: diag_env,
            returns: (0..255).to_a
          )
          exported = export_cmd.stdout.scan(/^\s*\[\s*\d+\]\s+([A-Za-z_]\w*)\s*$/).flatten

          # TEMPORARY: the first attempt's raw sample only showed the
          # Export Address Table (ordinals/addresses, no names) - the
          # actual names live in a separate, later "[.../Name Pointer]
          # Table" section. "Name Pointer" appears twice: once in the
          # "Number in:" summary near the top, once as this section's own
          # heading right before the listing - take the *last* occurrence
          # to land on the real listing, not the summary.
          unless dumped_raw_sample
            idx = export_cmd.stdout.rindex(/Name Pointer/)
            puts "==== raw #{dll} export name-table section sample ===="
            puts idx ? export_cmd.stdout[idx, 2000] : export_cmd.stdout[0, 1500]
            dumped_raw_sample = true
          end

          missing = funcs.reject { |f| exported.include?(f) }
          puts "#{dll} (#{dll_path}): #{funcs.size} imported, #{exported.size} exported, #{missing.size} NOT found in its export table: #{missing.inspect}"
        end
        puts "==== symbol diff complete ===="
      rescue StandardError => e
        puts "==== symbol diff diagnostic raised #{e.class}: #{e.message} ===="
      end
    end
  end
  # gcc's cc1->as handoff breaks silently (exit 1, zero diagnostic output)
  # whenever the *process that spawns gcc* was itself spawned with a
  # pipe-redirected stdout/stderr and the default close_others: true -
  # confirmed by re-running the exact same proven-working command from
  # both the real gem directory and the scratch directory that succeeded
  # standalone, in the same extconf.rb process: both now failed
  # identically, ruling out directory and ruling in "this specific
  # process" as the actual variable. RubyGems' own Gem::Ext::Builder.run
  # spawns `ruby.exe extconf.rb` via Open3.popen2e -> Open3.popen_run,
  # which calls Process.spawn with explicit pipe handles for in/out/err
  # and no close_others option at all (so it defaults to true) - meaning
  # extconf.rb's own process starts out in exactly that broken state
  # before gcc is ever invoked, and nothing gcc-side can fix that after
  # the fact. Patch Open3.popen_run directly (loaded by the "bundle
  # install" process itself when RubyGems requires "open3", no RUBYOPT
  # needed since that's not spawned through Bundler's own "clean env"
  # sanitization) to default close_others: false unless already set.
  #
  # Keep -save-temps=obj and the -pipe strip from LDFLAGS too (see the
  # mkmf.rb patch below) - gcc's own cc1->as pipe is a second, independent
  # instance of the same underlying issue one level further down.
  block "bundle install, dumping mkmf.log on failure" do
    if windows?
      open3_path = "#{install_dir}/embedded/lib/ruby/#{ruby_abi_version}/open3.rb"
      open3_marker = "close_others_fix"
      unless File.read(open3_path).include?(open3_marker)
        File.open(open3_path, "a") do |f|
          f.write(<<~RUBY)

            # #{open3_marker}
            class << Open3
              alias_method :popen_run_without_close_others_fix, :popen_run
              def popen_run(cmd, opts, child_io, parent_io, &block)
                opts[:close_others] = false unless opts.key?(:close_others)
                opts[:new_pgroup] = true unless opts.key?(:new_pgroup)
                popen_run_without_close_others_fix(cmd, opts, child_io, parent_io, &block)
              end
            end
          RUBY
        end
      end

      mkmf_path = "#{install_dir}/embedded/lib/ruby/#{ruby_abi_version}/mkmf.rb"
      patch_marker = "save_temps_obj_fix"
      unless File.read(mkmf_path).include?(patch_marker)
        File.open(mkmf_path, "a") do |f|
          f.write(<<~RUBY)

            # #{patch_marker}
            # -v: the real compile+link silently fails with zero
            # diagnostic output even now that the raw CreateProcessW
            # wrapper reliably succeeds for gcc itself - meaning gcc's
            # *own* sub-process chain (cc1 -> as -> collect2/ld) is what's
            # failing, not our ability to spawn gcc in the first place.
            # -v makes gcc print each of those sub-commands (and their
            # own exit status) to stderr before running them, to show
            # exactly which stage in that chain goes silent.
            $CFLAGS = "\#{$CFLAGS} -save-temps=obj -v"
            $CXXFLAGS = "\#{$CXXFLAGS} -save-temps=obj -v"
            $LDFLAGS = $LDFLAGS.gsub(/-pipe\\b/, "").strip

            # The exact same compile+link command, with the exact same gcc,
            # succeeds every time invoked via a raw Win32 CreateProcessW call
            # (what Mixlib::ShellOut/win32-process use) but fails silently
            # every time invoked via Ruby's own Process.spawn/system/IO.popen
            # - regardless of close_others, new_pgroup, explicit stdio
            # redirection, or routing through a real cmd.exe shell, and
            # regardless of how the calling ruby.exe process was itself
            # spawned. Call CreateProcessW directly via Fiddle (stdlib, no
            # gem needed) for mkmf's own compiler invocation instead of
            # relying on Ruby's spawning for just this one call.
            require "fiddle"
            require "fiddle/import"

            module Win32CreateProcess
              extend Fiddle::Importer
              dlload "kernel32.dll"

              typealias "DWORD", "unsigned int"
              typealias "HANDLE", "void*"
              typealias "LPWSTR", "void*"
              typealias "LPCWSTR", "void*"
              typealias "LPVOID", "void*"
              typealias "BOOL", "int"
              typealias "WORD", "unsigned short"

              STARTUPINFOW = struct [
                "DWORD cb",
                "LPWSTR lpReserved",
                "LPWSTR lpDesktop",
                "LPWSTR lpTitle",
                "DWORD dwX",
                "DWORD dwY",
                "DWORD dwXSize",
                "DWORD dwYSize",
                "DWORD dwXCountChars",
                "DWORD dwYCountChars",
                "DWORD dwFillAttribute",
                "DWORD dwFlags",
                "WORD wShowWindow",
                "WORD cbReserved2",
                "LPVOID lpReserved2",
                "HANDLE hStdInput",
                "HANDLE hStdOutput",
                "HANDLE hStdError",
              ]

              PROCESS_INFORMATION = struct [
                "HANDLE hProcess",
                "HANDLE hThread",
                "DWORD dwProcessId",
                "DWORD dwThreadId",
              ]

              SECURITY_ATTRIBUTES = struct [
                "DWORD nLength",
                "LPVOID lpSecurityDescriptor",
                "BOOL bInheritHandle",
              ]

              extern "BOOL CreateProcessW(LPCWSTR, LPWSTR, void*, void*, BOOL, DWORD, LPVOID, LPCWSTR, void*, void*)"
              extern "DWORD WaitForSingleObject(HANDLE, DWORD)"
              extern "BOOL GetExitCodeProcess(HANDLE, void*)"
              extern "BOOL CloseHandle(HANDLE)"
              extern "HANDLE CreateFileW(LPCWSTR, DWORD, DWORD, void*, DWORD, DWORD, HANDLE)"
              extern "BOOL TerminateProcess(HANDLE, unsigned int)"

              STARTF_USESTDHANDLES = 0x00000100
              WAIT_TIMEOUT = 0x00000102
              GENERIC_READ = 0x80000000
              GENERIC_WRITE = 0x40000000
              FILE_SHARE_READ = 0x00000001
              FILE_SHARE_WRITE = 0x00000002
              CREATE_ALWAYS = 2
              OPEN_EXISTING = 3
              FILE_ATTRIBUTE_NORMAL = 0x80
              INVALID_HANDLE_VALUE = (1 << 64) - 1

              # Reusing this process's own stdout/stderr handles (via
              # GetStdHandle) failed identically to Ruby's own spawning -
              # those handles are themselves inherited pipe write-ends from
              # however this ruby.exe process was itself spawned, which may
              # carry the same problem down to gcc's grandchildren. Open a
              # fresh, explicitly inheritable file handle for the child's
              # stdout/stderr instead, sidestepping whatever's inherited.
              def self.inheritable_handle(path, access, creation_disposition)
                sa = SECURITY_ATTRIBUTES.malloc(Fiddle::RUBY_FREE)
                sa.nLength = SECURITY_ATTRIBUTES.size
                sa.lpSecurityDescriptor = nil
                sa.bInheritHandle = 1

                path_wstr = (path + "\\0").encode("UTF-16LE")
                path_buf = Fiddle::Pointer.malloc(path_wstr.bytesize, Fiddle::RUBY_FREE)
                path_buf[0, path_wstr.bytesize] = path_wstr

                handle = CreateFileW(path_buf, access, FILE_SHARE_READ | FILE_SHARE_WRITE, sa, creation_disposition, FILE_ATTRIBUTE_NORMAL, nil)
                err = Fiddle.win32_last_error
                # CreateFileW returns INVALID_HANDLE_VALUE (all bits set,
                # not NULL) on failure - this was never checked before, so
                # a failure here would have silently handed a bogus handle
                # down into the handle list, surfacing later as
                # CreateProcessW's own opaque ERROR_INVALID_HANDLE instead
                # of pointing at the real failure.
                if handle.to_i == 0 || handle.to_i == INVALID_HANDLE_VALUE
                  raise "CreateFileW(\#{path}) failed, GetLastError=\#{err}"
                end
                handle
              end

              def self.inheritable_file_handle(path)
                inheritable_handle(path, GENERIC_WRITE, CREATE_ALWAYS)
              end

              # gcc/cc1/as never read from stdin during a compile, so rather
              # than relying on GetStdHandle(STD_INPUT_HANDLE) - which, in a
              # process spawned without a console or explicit stdin handle,
              # can return NULL/invalid, and including a NULL/invalid handle
              # in an explicit PROC_THREAD_ATTRIBUTE_HANDLE_LIST makes
              # CreateProcessW fail the whole call outright with
              # ERROR_INVALID_HANDLE (6) - open our own guaranteed-valid,
              # explicitly inheritable handle to the NUL device instead.
              def self.inheritable_null_read_handle
                inheritable_handle("NUL", GENERIC_READ, OPEN_EXISTING)
              end

              # PROC_THREAD_ATTRIBUTE_HANDLE_LIST (explicitly restricting
              # which handles this child inherits, instead of relying on
              # bInheritHandles=TRUE's "inherit everything inheritable"
              # default) was tried and reverted: CreateProcessW rejected
              # every single call with ERROR_INVALID_HANDLE (6), including
              # for a trivial "gcc --version" that succeeds reliably with
              # plain STARTUPINFOW - even after fixing every bug found
              # along the way (GetLastError capture timing, missing
              # SetHandleInformation, a handle_array GC-lifetime bug), and
              # with every individual handle/struct value confirmed
              # correct via Fiddle.win32_last_error and a full diagnostic
              # dump taken right at the point of failure. Whatever's
              # rejecting it isn't something this investigation could
              # pin down further without access to a real Windows box to
              # debug interactively, so fall back to plain STARTUPINFOW
              # with bInheritHandles=TRUE, which is the last mechanism
              # confirmed to actually work for spawning from this process.
              def self.run(command_line, out_path)
                out_handle = inheritable_file_handle(out_path)
                stdin_handle = inheritable_null_read_handle

                si = STARTUPINFOW.malloc(Fiddle::RUBY_FREE)
                si.cb = STARTUPINFOW.size
                si.dwFlags = STARTF_USESTDHANDLES
                si.hStdInput = stdin_handle
                si.hStdOutput = out_handle
                si.hStdError = out_handle

                pi = PROCESS_INFORMATION.malloc(Fiddle::RUBY_FREE)

                cmd_wstr = (command_line + "\\0").encode("UTF-16LE")
                cmd_buf = Fiddle::Pointer.malloc(cmd_wstr.bytesize, Fiddle::RUBY_FREE)
                cmd_buf[0, cmd_wstr.bytesize] = cmd_wstr

                # Fiddle.win32_last_error, not our own GetLastError() extern
                # call: every extern-function call Fiddle makes resets the
                # thread's Win32 last-error as a side effect of its own
                # marshalling/dispatch, so a *second*, separate Fiddle call
                # to GetLastError() can never see the error CreateProcessW
                # actually set - it would only ever observe whatever that
                # second call's own invocation left behind (empirically,
                # always 0). Fiddle captures the real value internally,
                # immediately after each native call returns, specifically
                # to work around this.
                ok = CreateProcessW(nil, cmd_buf, nil, nil, 1, 0, nil, nil, si, pi)
                err = Fiddle.win32_last_error
                raise "CreateProcessW failed, GetLastError=\#{err}" if ok == 0

                # A bounded wait, not INFINITE - if gcc's own children
                # genuinely deadlock on something pipe/handle-related (the
                # exact class of bug under investigation here), this must
                # not block the whole CI job for its full timeout. Treat a
                # timeout as a hard failure rather than retrying it as
                # "compiler said no", since something is actually stuck.
                wait_result = WaitForSingleObject(pi.hProcess, 60_000)
                if wait_result == WAIT_TIMEOUT
                  TerminateProcess(pi.hProcess, 1)
                  CloseHandle(pi.hProcess)
                  CloseHandle(pi.hThread)
                  CloseHandle(stdin_handle)
                  CloseHandle(out_handle)
                  raise "Win32CreateProcess.run timed out after 60s and was terminated: \#{command_line}"
                end

                exit_code_buf = Fiddle::Pointer.malloc(Fiddle::SIZEOF_INT, Fiddle::RUBY_FREE)
                GetExitCodeProcess(pi.hProcess, exit_code_buf)
                exit_code = exit_code_buf[0, Fiddle::SIZEOF_INT].unpack1("L")

                CloseHandle(pi.hProcess)
                CloseHandle(pi.hThread)
                CloseHandle(stdin_handle)
                CloseHandle(out_handle)

                exit_code
              end
            end

            # TEMPORARY diagnostic: a raw CreateProcessW call, from WITHIN
            # this exact embedded ruby.exe process, still failed identically
            # to Ruby's own spawning for the real gcc link - which actually
            # means the earlier "succeeds via Mixlib::ShellOut" baseline was
            # confounded: that ran in the *outer* RubyInstaller 3.2.5
            # process driving the Omnibus build script, a different Ruby
            # version/installation entirely, never from within this
            # embedded 3.4.0 process. Test whether ANY process spawn - not
            # nested, not nested-pipe-involving - succeeds from within this
            # exact process via this exact mechanism, to isolate whether the
            # problem is specific to nested grandchild spawning (gcc->cc1->
            # as) or something more fundamental about this process itself.
            diag_log = File.open(#{"#{install_dir}/embedded/_createprocess_diag.log".inspect}, "a")
            begin
              gcc_path = "\#{ENV['Path'].split(File::PATH_SEPARATOR).find { |p| File.exist?(File.join(p, 'gcc.exe')) }}/gcc.exe".tr("\\\\", "/")
              out_path = File.join(Dir.pwd, "_createprocess_diag_out.log")
              exit_code = Win32CreateProcess.run("\\"\#{gcc_path}\\" --version", out_path)
              output = File.exist?(out_path) ? File.read(out_path) : "(no output file)"
              diag_log.puts("\#{Time.now} pid=\#{Process.pid} cwd=\#{Dir.pwd} gcc_path=\#{gcc_path} exit_code=\#{exit_code}")
              diag_log.puts("output: \#{output.inspect}")
            rescue StandardError => e
              diag_log.puts("\#{Time.now} pid=\#{Process.pid} raised \#{e.class}: \#{e.message}")
            ensure
              diag_log.close
            end

            module MakeMakefile
              alias_method :xsystem_without_createprocess_fix, :xsystem

              def xsystem(command, werror: false)
                env, command = expand_command(command)
                Logging::open do
                  puts [env_quote(env), command.quote].join(' ')
                  if werror
                    result = nil
                    Logging.postpone do |log|
                      output = IO.popen(env, command, &:read)
                      result = ($?.success? and File.zero?(log.path))
                      output
                    end
                    result
                  else
                    saved_env = {}
                    env.each do |k, v|
                      saved_env[k] = ENV[k]
                      ENV[k] = v
                    end
                    begin
                      out_path = File.join(Dir.pwd, "_createprocess_out.log")
                      status = Win32CreateProcess.run(command, out_path) == 0
                      if File.exist?(out_path) && !File.zero?(out_path)
                        puts "==== \#{out_path} ===="
                        puts File.read(out_path)
                      end
                      status
                    ensure
                      saved_env.each { |k, v| ENV[k] = v }
                    end
                  end
                end
              end
            end
          RUBY
        end
      end
    end

    bundle_bin = embedded_bin("bundle")
    bundle_jobs = windows? ? 1 : 4
    # Retry with a short, fixed delay rather than Omnibus's own build_retries,
    # whose exponential backoff (5s, 10s, 20s, 40s...) would burn through most
    # of the job's 180-minute timeout sleeping rather than actually retrying
    # by around the 10th attempt. This isn't 100% deterministic (different
    # runs have gotten further than others under identical conditions), so
    # more, faster attempts within the same time budget is the goal.
    max_attempts = windows? ? 30 : 1
    max_attempts.times do |attempt|
      cmd = shellout("#{bundle_bin} install --jobs=#{bundle_jobs} --verbose", env: bundle_env, returns: [0, 5])
      puts cmd.stdout
      puts cmd.stderr
      break if cmd.exitstatus == 0

      Dir.glob("#{install_dir}/embedded/lib/ruby/gems/*/extensions/*/*/*/mkmf.log").each do |mkmf_log|
        puts "==== #{mkmf_log} ===="
        puts File.read(mkmf_log)
      end
      if attempt == max_attempts - 1
        createprocess_diag_log = "#{install_dir}/embedded/_createprocess_diag.log"
        if File.exist?(createprocess_diag_log)
          puts "==== #{createprocess_diag_log} ===="
          puts File.read(createprocess_diag_log)
        end
        raise Omnibus::CommandFailed.new(cmd)
      else
        puts "bundle install failed (attempt #{attempt + 1}/#{max_attempts}), retrying in 2s..."
        sleep 2
      end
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
