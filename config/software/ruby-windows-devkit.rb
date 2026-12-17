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

  # TEMPORARY diagnostic: the real build's gcc->cc1 handoff fails with
  # cc1.exe itself crashing (STATUS_ENTRYPOINT_NOT_FOUND) - a DLL is
  # found, but the wrong version, missing an exported function it
  # expects. Every DLL cc1.exe imports does resolve to a real file in
  # the right place (confirmed via objdump's PE import table) - so this
  # looks like gcc and one of its own runtime dependencies (isl, gmp,
  # mpc, mpfr, zstd, winpthreads, zlib) being mutually inconsistent, not
  # a missing/misplaced file. `ridk.cmd install` resolves to whatever's
  # currently on the MSYS2 mirrors with no version pinning at all, so
  # this could be a transient upstream packaging inconsistency. Check
  # for file-level corruption against pacman's own package database,
  # and force a full, consistent reinstall of the toolchain dependency
  # group so pacman's resolver reconciles everything together.
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc " \
    "'pacman -Qkk mingw-w64-ucrt-x86_64-gcc mingw-w64-ucrt-x86_64-isl " \
    "mingw-w64-ucrt-x86_64-gmp mingw-w64-ucrt-x86_64-mpc " \
    "mingw-w64-ucrt-x86_64-mpfr mingw-w64-ucrt-x86_64-zstd " \
    "mingw-w64-ucrt-x86_64-winpthreads mingw-w64-ucrt-x86_64-zlib'",
    env: env, returns: (0..255).to_a, log_level: :info, live_stream: $stdout

  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc " \
    "'pacman --noconfirm -S --needed mingw-w64-ucrt-x86_64-toolchain'",
    env: env, log_level: :info, live_stream: $stdout

end
