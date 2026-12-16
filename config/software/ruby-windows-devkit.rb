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
  msys_dir = "#{embedded_dir}/msys64"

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
  command "#{msys_dir}/usr/bin/bash.exe -lc 'pacman --noconfirm -S --needed mingw-w64-ucrt-x86_64-toolchain'", env: env

  # TEMPORARY diagnostic: gcc.exe is confirmed installed and runnable on its
  # own, but mkmf's compile+link probe still fails with "the compiler failed
  # to generate an executable file." Run the same kind of probe mkmf does
  # (compile+link a trivial program using __builtin_clz, with the same
  # CFLAGS/LDFLAGS metasploit-framework.rb's bundle_env sets) and force this
  # to fail so Omnibus prints the full compiler/linker output. Remove before
  # merging.
  command "#{msys_dir}/usr/bin/bash.exe -lc 'printf \"int main(void) { return __builtin_clz(2); }\\n\" > /tmp/probe.c && cat /tmp/probe.c && gcc -IC:/metasploit-framework/embedded/include -m64 -O3 -march=x86-64 -LC:/metasploit-framework/embedded/lib -m64 -fno-lto -o /tmp/probe.exe /tmp/probe.c; echo COMPILE_EXIT=$?; /tmp/probe.exe; echo RUN_EXIT=$?; exit 1'", env: env
end
