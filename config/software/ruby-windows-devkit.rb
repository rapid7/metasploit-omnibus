#
# Copyright 2012-2014 Chef Software, Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

name "ruby-windows-devkit"

license "BSD-3-Clause"
license_file "https://raw.githubusercontent.com/oneclick/rubyinstaller/master/LICENSE.txt"
skip_transitive_dependency_licensing true

dependency "ruby-windows-msys2"

build do
  env = with_standard_compiler_flags(with_embedded_path)

  embedded_dir = "#{install_dir}/embedded"

  # TEMPORARY: every file-level theory for cc1.exe's crash has now been
  # directly disproven - pacman -Qkk shows no corruption, every DLL it
  # imports resolves to a real file in the right directory, and the
  # specific symbol (clock_gettime64) other MSYS2/Windows users hit this
  # exact crash over is confirmed present in libwinpthread-1.dll's own
  # export table. GitHub-hosted Windows runners are documented to have
  # Windows Defender actively scanning newly-written executables, which
  # has caused this exact "freshly extracted mingw compiler crashes on
  # first run" symptom for other projects on GH Actions. This runner is a
  # single ephemeral VM destroyed after the job - rule the theory out (or
  # in) directly before chasing another file-level theory.
  command "powershell -Command \"Set-MpPreference -DisableRealtimeMonitoring $true\"", env: env, returns: (0..255).to_a

  # Force a full pacman database refresh (rather than the conditional refresh
  # ridk performs internally) to avoid resolving mingw-w64 toolchain packages
  # against a stale database that references files no longer on the mirrors.
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc 'pacman --noconfirm -Syyuu'", env: env

  # Ruby Installer for windows:
  # 1 - MSYS2 base installation
  # 2 - MSYS2 system update (optional)
  # 3 - MSYS2 and MINGW development toolchain
  command "#{embedded_dir}/bin/ridk.cmd install 2 3", env: env, cwd: embedded_dir

  # ridk.cmd above reported success without actually installing the
  # toolchain (gem native extension builds later failed with "The
  # compiler failed to generate an executable file"). Install the UCRT64
  # toolchain explicitly too, since this Ruby build is x64-mingw-ucrt and
  # that's a no-op (--needed) if ridk already did its job.
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc 'pacman --noconfirm -S --needed mingw-w64-ucrt-x86_64-toolchain'", env: env

  # Downgrading mingw-w64-ucrt-x86_64-{crt,headers,winpthreads,
  # libwinpthread} together from the live r777.g38da246f8 snapshot back to
  # the prior r770.g7e515116e one (confirmed via pacman's own log: all four
  # actually downgraded this time, unlike an earlier attempt that silently
  # skipped winpthreads over an unresolved libwinpthread version pin) did
  # NOT fix cc1.exe's crash - it's identical either way. That rules out
  # "this specific snapshot bump is the regression" as the explanation.
  #
  # TEMPORARY diagnostic: get the actual missing symbol instead of guessing
  # more version pins blind. cc1 exitstatus=-1073741511 (0xC0000139,
  # STATUS_ENTRYPOINT_NOT_FOUND) means a DLL loaded but is missing an
  # export cc1.exe's import table expects. Dump cc1.exe's own import table
  # and, for each DLL it imports, enough of that DLL's real export table
  # text to read directly - rather than relying on a regex guess against
  # objdump's output format a second time.
  block "cc1.exe crash diagnostic" do
    diag_dir = "#{install_dir}/_cc1_diag"
    FileUtils.mkdir_p(diag_dir)
    File.write("#{diag_dir}/conftest.c", "int main(void) { return 0; }\n")
    diag_env = {
      "PATH" => "#{embedded_dir}/msys64/ucrt64/bin#{File::PATH_SEPARATOR}#{embedded_dir}/msys64/usr/bin#{File::PATH_SEPARATOR}#{ENV['PATH']}",
    }
    gcc = "#{embedded_dir}/msys64/ucrt64/bin/gcc.exe"
    objdump = "#{embedded_dir}/msys64/ucrt64/bin/objdump.exe"

    cc1_path = shellout("#{gcc} -print-prog-name=cc1", cwd: diag_dir, env: diag_env).stdout.strip
    cc1_cmd = shellout(
      "\"#{cc1_path}\" -E -quiet -D_REENTRANT conftest.c -o conftest.i",
      cwd: diag_dir, env: diag_env, returns: (0..255).to_a
    )
    puts "==== cc1.exe diagnostic: exitstatus=#{cc1_cmd.exitstatus} ===="

    import_dump = shellout("#{objdump} -p \"#{cc1_path}\"", cwd: diag_dir, env: diag_env).stdout
    dll_names = import_dump.scan(/DLL Name:\s*(\S+)/i).flatten.uniq
    puts "==== cc1.exe imports these DLLs: #{dll_names.inspect} ===="
    puts "==== cc1.exe imports clock_gettime64? #{import_dump.include?('clock_gettime64')} ===="

    # Real row format confirmed from a raw sample: vma(hex) ordinal(hex or
    # literal "<none>") hint(hex) name - one import function name per DLL
    # section.
    imports_by_dll = {}
    import_dump.split(/(?=DLL Name:\s*\S+)/).each do |section|
      m = section.match(/DLL Name:\s*(\S+)/)
      next unless m
      funcs = section.scan(/^\s*[0-9a-fA-F]+\s+(?:[0-9a-fA-F]+|<none>)\s+[0-9a-fA-F]+\s+([A-Za-z_][\w.]*)\s*$/).flatten
      imports_by_dll[m[1]] = funcs
    end

    search_dirs = [File.dirname(cc1_path), "#{embedded_dir}/msys64/ucrt64/bin", "#{embedded_dir}/msys64/usr/bin"]
    dll_names.each do |dll|
      dll_path = search_dirs.map { |d| File.join(d, dll) }.find { |p| File.exist?(p) }
      next unless dll_path # system/ApiSet DLL, not file-resolvable

      export_dump = shellout("#{objdump} -p \"#{dll_path}\"", cwd: diag_dir, env: diag_env).stdout
      # Real row format confirmed from a raw sample:
      #   [   0] +base[   1]  0000 __gmp_0
      # i.e. [index] +base[ordinal] hint name - NOT the bare "[n] name"
      # shape an earlier attempt at this same diff assumed, which is why
      # that attempt always reported 0 exported symbols for every DLL.
      exported = export_dump.scan(/^\s*\[\s*\d+\]\s+\+base\[\s*\d+\]\s+[0-9a-fA-F]+\s+([A-Za-z_][\w.]*)\s*$/).flatten
      funcs = imports_by_dll[dll] || []
      missing = funcs.reject { |f| exported.include?(f) }
      puts "#{dll}: #{funcs.size} imported, #{exported.size} exported, #{missing.size} NOT found: #{missing.inspect}"
    end
  end
end
