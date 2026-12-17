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

  # TEMPORARY: the latest gcc/binutils (16.2.0-7 / 2.47-5) silently fail to
  # link native gem extensions on Windows CI specifically when invoked via
  # Ruby's own process-spawning (as opposed to Omnibus's own shellout) -
  # gcc/ld exit 1 with zero diagnostic output, after a `gcc -v` trace shows
  # cc1.exe piping into as.exe, as.exe printing its version banner, then
  # nothing. Pin back to an older, more established gcc/binutils pairing
  # still available in repo.msys2.org's retention pool, to test whether
  # this is a regression in the current toolchain snapshot rather than
  # something fixable on the Ruby/Omnibus side. Remove once no longer
  # needed, or make permanent if this turns out to be the real fix.
  gcc_pkg = "mingw-w64-ucrt-x86_64-gcc-15.2.0-14-any.pkg.tar.zst"
  binutils_pkg = "mingw-w64-ucrt-x86_64-binutils-2.46.1-2-any.pkg.tar.zst"
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc " \
    "'pacman --noconfirm -U https://repo.msys2.org/mingw/ucrt64/#{gcc_pkg} https://repo.msys2.org/mingw/ucrt64/#{binutils_pkg}'",
    env: env

  # Record the actual installed gcc/binutils version so it's visible in CI
  # output alongside build results. A successful command's stdout only
  # streams at Omnibus's :debug log level, which doesn't show up in
  # captured CI output - force it to :info so it's actually visible.
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc '/ucrt64/bin/gcc.exe --version; /ucrt64/bin/as.exe --version; pacman -Q mingw-w64-ucrt-x86_64-gcc mingw-w64-ucrt-x86_64-binutils'", env: env, log_level: :info, live_stream: $stdout
end
