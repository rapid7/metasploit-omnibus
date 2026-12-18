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

  # Force a full pacman database refresh (rather than the conditional refresh
  # ridk performs internally) to avoid resolving mingw-w64 toolchain packages
  # against a stale database that references files no longer on the mirrors.
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc 'pacman --noconfirm -Syyuu'", env: env

  # Ruby Installer for windows:
  # 1 - MSYS2 base installation
  # 2 - MSYS2 system update (optional)
  # 3 - MSYS2 and MINGW development toolchain
  command "#{embedded_dir}/bin/ridk.cmd install 2 3", env: env, cwd: embedded_dir

  # TEMPORARY diagnostic: our own pacman-resolved mingw-w64-ucrt-x86_64-gcc
  # (currently 16.2.0-7) crashes cc1.exe with STATUS_ENTRYPOINT_NOT_FOUND
  # on every invocation. ruby/setup-msys2-gcc - the Ruby core team's own
  # project providing the pinned MSYS2 toolchain for ruby/setup-ruby,
  # used across a huge fraction of Ruby's Windows CI - publishes a daily
  # rebuilt snapshot that, as of today, bundles the *exact same* gcc
  # 16.2.0-7 and mingw-w64 crt/headers r777.g38da246f8 we have, with no
  # matching crash reports anywhere. That means gcc 16.2.0-7 itself is
  # very unlikely to be broken outright - something about *how we
  # acquire/install it* (pacman resolving/upgrading packages in place
  # inside our own already-initialized msys64, vs. a clean single-
  # archive extraction) is a more likely trigger. Test that directly:
  # download their exact snapshot and see if cc1.exe still crashes when
  # it's the same gcc build obtained a different way.
  block "ruby/setup-msys2-gcc snapshot diagnostic" do
    diag_dir = "#{install_dir}/_setup_msys2_gcc_diag"
    FileUtils.mkdir_p(diag_dir)
    snapshot_7z = "#{diag_dir}/msys2-ucrt64.7z"
    snapshot_dir = "#{diag_dir}/msys64"

    shellout!("curl -fsSL -o \"#{snapshot_7z}\" \"https://github.com/ruby/setup-msys2-gcc/releases/latest/download/msys2-ucrt64.7z\"")
    shellout!("7z x \"#{snapshot_7z}\" -aoa -bd -o\"#{snapshot_dir}\"")

    File.write("#{diag_dir}/conftest.c", "int main(void) { return 0; }\n")

    ours_env = {
      "PATH" => "#{embedded_dir}/msys64/ucrt64/bin#{File::PATH_SEPARATOR}#{embedded_dir}/msys64/usr/bin#{File::PATH_SEPARATOR}#{ENV['PATH']}",
    }
    theirs_env = {
      "PATH" => "#{snapshot_dir}/ucrt64/bin#{File::PATH_SEPARATOR}#{snapshot_dir}/usr/bin#{File::PATH_SEPARATOR}#{ENV['PATH']}",
    }

    ours_version = shellout("#{embedded_dir}/msys64/ucrt64/bin/gcc.exe -dumpfullversion -dumpversion", cwd: diag_dir, env: ours_env).stdout.strip
    theirs_version = shellout("#{snapshot_dir}/ucrt64/bin/gcc.exe -dumpfullversion -dumpversion", cwd: diag_dir, env: theirs_env).stdout.strip
    puts "==== our gcc version: #{ours_version.inspect}, theirs: #{theirs_version.inspect} ===="

    ours_cmd = shellout("#{embedded_dir}/msys64/ucrt64/bin/gcc.exe -v -o ours.exe conftest.c", cwd: diag_dir, env: ours_env, returns: (0..255).to_a)
    puts "==== OUR pacman-resolved gcc: exitstatus=#{ours_cmd.exitstatus}, ours.exe exists? #{File.exist?("#{diag_dir}/ours.exe")} ===="

    theirs_cmd = shellout("#{snapshot_dir}/ucrt64/bin/gcc.exe -v -o theirs.exe conftest.c", cwd: diag_dir, env: theirs_env, returns: (0..255).to_a)
    puts "==== THEIR setup-msys2-gcc snapshot: exitstatus=#{theirs_cmd.exitstatus}, theirs.exe exists? #{File.exist?("#{diag_dir}/theirs.exe")} ===="
  end
end
