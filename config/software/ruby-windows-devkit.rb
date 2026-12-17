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

  # ridk.cmd above reported success without actually installing the
  # toolchain (gem native extension builds later failed with "The
  # compiler failed to generate an executable file"). Install the UCRT64
  # toolchain explicitly too, since this Ruby build is x64-mingw-ucrt and
  # that's a no-op (--needed) if ridk already did its job.
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc 'pacman --noconfirm -S --needed mingw-w64-ucrt-x86_64-toolchain'", env: env

  # The Windows build was last known-good on 2026-12-12 (Jenkins #508),
  # days before this pipeline started forcing a full pacman database
  # refresh (`-Syyuu` above, see rapid7/metasploit-omnibus#265's mirror-
  # desync fix). Before that fix, a stale local database most likely kept
  # CI from ever resolving past whatever mingw-w64-ucrt-x86_64-crt/
  # headers/winpthreads snapshot predated 14.0.0.r777.g38da246f8
  # (published 2026-12-03, re-packaged with no code change on 2026-12-07)
  # - gcc itself hasn't changed since 2026-08-08, ruling it out as the
  # trigger. With a full refresh now resolving straight to that r777
  # snapshot, cc1.exe crashes on every invocation with
  # STATUS_ENTRYPOINT_NOT_FOUND (0xC0000139) - a documented MSYS2/
  # mingw-w64 Windows failure mode caused by a runtime DLL missing an
  # export cc1.exe expects (see msys2/MINGW-packages#24355). `pacman -Qkk`
  # confirms the installed files aren't locally corrupted - this is the
  # published package itself. Downgrade to the prior snapshot,
  # 14.0.0.r770.g7e515116e (published 2026-12-01, the last one old enough
  # to plausibly match the last known-good build) until MSYS2 publishes a
  # working snapshot newer than r777.
  #
  # winpthreads is split into a dev package (winpthreads) and a runtime
  # lib package (libwinpthread) with an exact-version dependency between
  # them - pinning winpthreads alone left pacman unable to resolve that
  # dependency, so it silently skipped the downgrade entirely and kept
  # running against r777's libwinpthread-1.dll (confirmed: the first
  # attempt at this pin still crashed identically). Pin libwinpthread too.
  pinned_mingw_runtime_pkgs = %w[crt headers winpthreads libwinpthread].map do |pkg|
    "https://repo.msys2.org/mingw/ucrt64/mingw-w64-ucrt-x86_64-#{pkg}-14.0.0.r770.g7e515116e-1-any.pkg.tar.zst"
  end
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc " \
    "'pacman --noconfirm -U #{pinned_mingw_runtime_pkgs.join(' ')}'",
    env: env, log_level: :info, live_stream: $stdout

  # Confirm the pin took and nothing else is locally corrupted against
  # pacman's own package database (this would not have caught the r777
  # issue above - it's a legitimate published package, not corruption -
  # but it's cheap, useful signal for any future toolchain problem).
  command "#{embedded_dir}/msys64/usr/bin/bash.exe -lc " \
    "'pacman -Qkk mingw-w64-ucrt-x86_64-gcc mingw-w64-ucrt-x86_64-isl " \
    "mingw-w64-ucrt-x86_64-gmp mingw-w64-ucrt-x86_64-mpc " \
    "mingw-w64-ucrt-x86_64-mpfr mingw-w64-ucrt-x86_64-zstd " \
    "mingw-w64-ucrt-x86_64-winpthreads mingw-w64-ucrt-x86_64-libwinpthread " \
    "mingw-w64-ucrt-x86_64-zlib mingw-w64-ucrt-x86_64-crt " \
    "mingw-w64-ucrt-x86_64-headers'",
    env: env, returns: (0..255).to_a, log_level: :info, live_stream: $stdout
end
