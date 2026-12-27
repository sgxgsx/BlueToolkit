#!/bin/bash
INSTALL_DIR=/usr/share/BlueToolkit
TOOLS_DIR=/usr/share/BlueToolkit/modules/tools
DEV_MODE=false
ALREADY_INSTALLED=false


# If not root, exit
if [ "$EUID" -ne 0 ]; then
    echo "Error: This script requires root privileges. Please run with sudo."
    exit 1
fi

# Parse command line arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    -dev)
      DEV_MODE=true
      shift
      ;;
    *)
      shift
      ;;
  esac
done

# --- Distro-aware system dependency installation ---------------------------
# BlueToolkit supports Debian/Ubuntu (apt) and Arch-based distributions such
# as CachyOS, Manjaro and EndeavourOS (pacman). Dependencies are mapped to
# distro-appropriate package names, and packages that are already satisfied
# on the system -- including compatible providers such as zlib-ng-compat,
# which provides "zlib" on CachyOS -- are skipped instead of being requested
# again. This avoids unresolvable conflicts like:
#   zlib-1:1.4-1.1 and zlib-ng-compat-2.3.3-3 are in conflict
# If a package transaction still fails, the installer reports which
# dependency group and packages caused the failure before exiting.

# Detect the distro family from /etc/os-release and set DISTRO_FAMILY to
# "debian" (apt) or "arch" (pacman). Exits with a clear message when the
# distribution is not supported.
detect_distro_family() {
  DISTRO_FAMILY=""
  local os_id="" os_like=""
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    os_id="${ID:-}"
    os_like="${ID_LIKE:-}"
  fi
  case " $os_id $os_like " in
    *" debian "*|*" ubuntu "*|*" kali "*|*" raspbian "*|*" linuxmint "*|*" pop "*|*" elementary "*|*" zorin "*|*" mx "*|*" devuan "*)
      DISTRO_FAMILY="debian"
      ;;
    *" arch "*|*" cachyos "*|*" manjaro "*|*" endeavouros "*|*" artix "*|*" garuda "*|*" arcolinux "*|*" blackarch "*)
      DISTRO_FAMILY="arch"
      ;;
  esac
  # Fallback for derivatives not listed above: use the package manager that
  # is actually present on the system.
  if [ -z "$DISTRO_FAMILY" ]; then
    if command -v pacman &> /dev/null; then
      DISTRO_FAMILY="arch"
    elif command -v apt-get &> /dev/null; then
      DISTRO_FAMILY="debian"
    fi
  fi
  if [ -z "$DISTRO_FAMILY" ]; then
    echo "Error: Unsupported distribution '${os_id:-unknown}'." >&2
    echo "BlueToolkit currently supports Debian/Ubuntu (apt) and Arch-based" >&2
    echo "distributions (pacman), e.g. CachyOS, Manjaro and EndeavourOS." >&2
    exit 1
  fi
  echo "Detected distribution family: $DISTRO_FAMILY"
}

# Map the logical dependency groups to distro-specific package names.
# Group order and comments mirror the original Debian package list.
set_dependency_packages() {
  case "$DISTRO_FAMILY" in
    debian)
      PKG_CORE=(python3 python3-dev python3-pip build-essential python3-venv)
      PKG_BLUETOOTH=(bluez bluetooth libbluetooth-dev)
      PKG_PULSE=(pulseaudio-module-bluetooth)
      PKG_DEV=(zstd unzip git rfkill meson patchelf ubertooth adb python3-cairo-dev libcairo2-dev libgirepository1.0-dev libdbus-1-dev bluez-tools xterm)
      PKG_LIBS=(libncursesw5-dev libssl-dev libsqlite3-dev tk-dev libgdbm-dev libc6-dev libbz2-dev zlib1g-dev libncurses5-dev libnss3-dev libreadline-dev libffi-dev wget)
      PKG_ARM=(binutils-arm-linux-gnueabi openjdk-17-jdk openjdk-17-jre android-sdk-platform-tools)
      PKG_BRAKTOOTH=(libgflags-dev libgoogle-glog-dev liblua5.2-dev)
      ;;
    arch)
      # Arch equivalents. Notes:
      # - python3-dev has no separate Arch package (headers ship with python).
      # - build-essential is the base-devel group.
      # - libbluetooth-dev is provided by bluez-libs.
      # - pulseaudio-module-bluetooth is provided by pulseaudio-bluetooth.
      # - adb / android-sdk-platform-tools are provided by android-tools.
      # - zlib1g-dev is provided by zlib; on CachyOS the installed
      #   zlib-ng-compat package also provides zlib and satisfies it, so it
      #   is skipped instead of conflicting.
      # - binutils-arm-linux-gnueabi has no exact Arch equivalent;
      #   arm-none-eabi-binutils is the closest extra-repo package.
      # - openjdk-17-* maps to the current jdk-openjdk/jre-openjdk.
      PKG_CORE=(python python-pip base-devel)
      PKG_BLUETOOTH=(bluez bluez-utils bluez-libs)
      PKG_PULSE=(pulseaudio-bluetooth)
      PKG_DEV=(zstd unzip git rfkill meson patchelf ubertooth android-tools python-cairo cairo gobject-introspection dbus bluez-utils xterm)
      PKG_LIBS=(ncurses openssl sqlite tk gdbm glibc bzip2 zlib nss readline libffi wget)
      PKG_ARM=(arm-none-eabi-binutils jdk-openjdk jre-openjdk android-tools)
      # libgflags-dev -> gflags, libgoogle-glog-dev -> glog, liblua5.2-dev -> lua52
      PKG_BRAKTOOTH=(gflags glog lua52)
      ;;
  esac
}

# Return 0 when $1 is already satisfied on this system, i.e. installed
# directly or provided by an installed compatible package (for example
# "zlib" is satisfied by "zlib-ng-compat" on CachyOS).
package_satisfied() {
  local pkg="$1"
  case "$DISTRO_FAMILY" in
    arch)
      # pacman -T checks installed packages including their "provides".
      pacman -T "$pkg" &> /dev/null
      ;;
    debian)
      dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"
      ;;
  esac
}

# Refresh the package metadata (equivalent of apt-get update).
refresh_package_metadata() {
  case "$DISTRO_FAMILY" in
    arch)
      if ! command -v pacman &> /dev/null; then
        echo "Error: pacman was not found, but this system was detected as Arch-based." >&2
        exit 1
      fi
      pacman -Sy --noconfirm
      ;;
    debian)
      if ! command -v apt-get &> /dev/null; then
        echo "Error: apt-get was not found, but this system was detected as Debian-based." >&2
        exit 1
      fi
      apt-get update
      ;;
  esac
}

# Explain a failed package transaction: name the dependency group and the
# packages that could not be installed, and surface any conflicts reported
# by the package manager.
report_install_failure() {
  local group="$1"; shift
  local log_file="$1"; shift
  echo "" >&2
  echo "Error: Failed to install dependency group '$group'." >&2
  echo "Packages that could not be installed: $*" >&2
  if grep -qi "conflict" "$log_file"; then
    echo "The package manager reported a conflict:" >&2
    grep -i "conflict" "$log_file" | sed 's/^/  /' >&2
    echo "A conflicting package is already installed on this system." >&2
    echo "BlueToolkit skips dependencies that are already satisfied (including" >&2
    echo "compatible providers such as zlib-ng-compat for zlib), so this conflict" >&2
    echo "could not be resolved automatically. Remove the conflicting package" >&2
    echo "only if you intend to replace it, then re-run the installer." >&2
  else
    echo "Package manager output (last lines):" >&2
    tail -n 20 "$log_file" | sed 's/^/  /' >&2
  fi
  echo "Installation aborted. Please resolve the problem above and re-run the installer." >&2
}

# Install one logical dependency group. Usage:
#   install_group "System libraries" pkg1 pkg2 ...
# Already-satisfied packages are skipped. On failure the installer explains
# which group and packages failed (including any package conflicts reported
# by the package manager) and exits non-zero.
install_group() {
  local group="$1"; shift
  local to_install=() pkg
  for pkg in "$@"; do
    if package_satisfied "$pkg"; then
      echo "  [skip] $pkg (already satisfied)"
    else
      to_install+=("$pkg")
    fi
  done
  # De-duplicate while preserving order.
  local seen="" deduped=() p
  for p in "${to_install[@]}"; do
    case " $seen " in
      *" $p "*) ;;
      *) seen="$seen $p"; deduped+=("$p") ;;
    esac
  done
  to_install=("${deduped[@]}")
  if [ "${#to_install[@]}" -eq 0 ]; then
    echo "Dependency group '$group': all packages already satisfied."
    return 0
  fi
  echo "Installing dependency group '$group': ${to_install[*]}"
  local log_file rc=0
  log_file="$(mktemp)"
  case "$DISTRO_FAMILY" in
    arch)
      pacman -S --noconfirm --needed "${to_install[@]}" 2>&1 | tee "$log_file"
      rc=${PIPESTATUS[0]}
      ;;
    debian)
      apt-get install -y -- "${to_install[@]}" 2>&1 | tee "$log_file"
      rc=${PIPESTATUS[0]}
      ;;
  esac
  if [ "$rc" -ne 0 ]; then
    report_install_failure "$group" "$log_file" "${to_install[@]}"
    rm -f "$log_file"
    exit 1
  fi
  rm -f "$log_file"
}

detect_distro_family
set_dependency_packages

if [ -d "$INSTALL_DIR" ]; then
  if bluekit -h &> /dev/null; then
    ALREADY_INSTALLED=true
  fi
fi

if [ "$ALREADY_INSTALLED" = false ]; then
  echo "Installing BlueToolkit..."

  refresh_package_metadata
  # Core Python and build essentials
  install_group "Core Python and build essentials" "${PKG_CORE[@]}"
  # Bluetooth core dependencies
  install_group "Bluetooth core dependencies" "${PKG_BLUETOOTH[@]}"
  # PulseAudio Bluetooth module
  install_group "PulseAudio Bluetooth module" "${PKG_PULSE[@]}"
  # Development, system utilities and Python dependencies
  install_group "Development, system utilities and Python dependencies" "${PKG_DEV[@]}"
  # System libraries (zlib is included; on CachyOS zlib-ng-compat satisfies it)
  install_group "System libraries" "${PKG_LIBS[@]}"
  # ARM and Android tools
  install_group "ARM and Android tools" "${PKG_ARM[@]}"

  # Configure Bluetooth adapter
  killall pulseaudio
  -u vagrant pulseaudio --start
  systemctl restart bluetooth

  # Creating a base directory and assigning to a current user
  mkdir /usr/share/BlueToolkit
  chown -R $SUDO_USER:$SUDO_USER /usr/share/BlueToolkit



  # cloning bluekit
  mkdir -p /usr/share/BlueToolkit/.logs 
  mkdir /usr/share/BlueToolkit/modules

  cp -r $PWD/BlueToolkit/exploits /usr/share/BlueToolkit/
  cp -r $PWD/BlueToolkit/hardware /usr/share/BlueToolkit/


  mkdir $TOOLS_DIR -p

  python3 -m venv /usr/share/BlueToolkit/.venv
  source /usr/share/BlueToolkit/.venv/bin/activate
  python3 -m pip install tabulate colorama pwntools cmd2 pure-python-adb pyelftools==0.29 scapy psutil tqdm pyyaml setuptools #--break-system-packages

  # Install pybluez
  python3 -m pip install git+https://github.com/pybluez/pybluez.git#egg=pybluez #--break-system-packages



  if [ "$DEV_MODE" = true ]; then
      # In dev mode we clone bluekit and install it in editable mode
      echo "Installing bluekit in development mode..."

      git clone https://github.com/sacca97/pybtool.git $PWD/BlueToolkit/pybtool
      pip install -e $PWD/BlueToolkit/pybtool

      pip install -e $PWD/BlueToolkit/bluekit/ --no-deps
  else
      # In normal mode we install bluekit from github directly
      echo "Installing bluekit..."
      pip install $PWD/bluekit/
  fi


  #### BluetoothAssistant
  ##### Needs access to the phone, it should be plugged in!!
  git clone https://github.com/sgxgsx/BluetoothAssistant /usr/share/BlueToolkit/modules/BluetoothAssistant
  chmod +x /usr/share/BlueToolkit/modules/BluetoothAssistant/install.sh

  # TODO: check if I can detect the phone already

  #### Bdaddr 
  git clone https://github.com/thxomas/bdaddr /usr/share/BlueToolkit/modules/bdaddr

  make -C /usr/share/BlueToolkit/modules/bdaddr


  ## Installing tools in modules/tools


  #### Installing BLUR

  # cd $TOOLS_DIR
  git clone https://github.com/francozappa/blur $TOOLS_DIR/blur

  #### Installing Internalblue, blueborne, bleedingteeth, custom_exploits
  git clone --single-branch --branch development https://github.com/sgxgsx/bluetoothexploits $TOOLS_DIR/blueexploits

  cp -r $TOOLS_DIR/blueexploits/*/ $TOOLS_DIR/
  rm -rf $TOOLS_DIR/blueexploits

  gcc -o $TOOLS_DIR/bleedingtooth/poc_badchoice_cve_2020_12352 $TOOLS_DIR/bleedingtooth/poc_badchoice_cve_2020_12352.c -lbluetooth
  gcc -o $TOOLS_DIR/bleedingtooth/poc_badkarma_cve_2020_12351 $TOOLS_DIR/bleedingtooth/poc_badkarma_cve_2020_12351.c -lbluetooth
  gcc -o $TOOLS_DIR/bleedingtooth/poc_badvibes_cve_2020_24490 $TOOLS_DIR/bleedingtooth/poc_badvibes_cve_2020_24490.c -lbluetooth
  gcc -o $TOOLS_DIR/bleedingtooth/exploit $TOOLS_DIR/bleedingtooth/exploit.c -lbluetooth

  #### Internal Blue

  git clone https://github.com/seemoo-lab/internalblue $TOOLS_DIR/internalblue

  cp $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect.py $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect_0a_00.py 
  cp $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect.py $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect_16_0b.py 
  cp $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect.py $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect_20_17.py 
  rm -f $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect.py
  sed -i 's/LMP_VSC_CMD_START = 0x0f/LMP_VSC_CMD_START = 0x0a/' $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect_0a_00.py
  sed -i 's/LMP_VSC_CMD_END = 0x06/LMP_VSC_CMD_END = 0x00/' $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect_0a_00.py
  sed -i 's/LMP_VSC_CMD_START = 0x0f/LMP_VSC_CMD_START = 0x16/' $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect_16_0b.py
  sed -i 's/LMP_VSC_CMD_END = 0x06/LMP_VSC_CMD_END = 0x0b/' $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect_16_0b.py
  sed -i 's/LMP_VSC_CMD_START = 0x0f/LMP_VSC_CMD_START = 0x20/' $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect_20_17.py
  sed -i 's/LMP_VSC_CMD_END = 0x06/LMP_VSC_CMD_END = 0x17/' $TOOLS_DIR/internalblue/examples/nexus5/CVE_2018_19860_Crash_on_Connect_20_17.py

  python3 -m pip install https://github.com/seemoo-lab/internalblue/archive/master.zip # --break-system-packages

  #### Blueborne 

  # cd $TOOLS_DIR/blueborne
  git clone https://github.com/sgxgsx/blueborne-CVE-2017-1000251 $TOOLS_DIR/blueborne/blueborne-CVE-2017-1000251
  # cd $TOOLS_DIR/blueborne/blueborne-CVE-2017-1000251
  gcc -o $TOOLS_DIR/blueborne/blueborne-CVE-2017-1000251/blueborne_cve_2017_1000251 $TOOLS_DIR/blueborne/blueborne-CVE-2017-1000251/blueborne.c -lbluetooth
  export PYTHONPATH=$PYTHONPATH:$(pwd)/tools/blueborne

  # Scapy PATCH (Github - I get a python error during the blueborne scan #12) TODO: check if I can fix this
  PYTHON_VERSION=$(find /usr/share/BlueToolkit/.venv/lib/ -maxdepth 1 -type d -name "python3.*" -printf "%f\n" | head -n 1)
  FILE_PATH="/usr/share/BlueToolkit/.venv/lib/${PYTHON_VERSION}/site-packages/scapy/layers/bluetooth.py"
  ## First update ConfReq
  #perl -i -p0e 's/class L2CAP_ConfReq.*?fields_desc.*?\n\n/class L2CAP_ConfReq(Packet):\n    name = "L2CAP Conf Req"\n    fields_desc = [ LEShortField("dcid",0),\n                    LEShortField("flags",0),\n                    ByteField("type",0),\n                    ByteField("length",0),\n                    ByteField("identifier",0),\n                    ByteField("servicetype",0),\n                    LEShortField("sdusize",0),\n                    LEIntField("sduarrtime",0),\n                    LEIntField("accesslat",0),\n                    LEIntField("flushtime",0)]\n\n/s' "$FILE_PATH"
  ## Then update ConfResp with much more specific boundaries
  #perl -i -p0e 's/class L2CAP_ConfResp.*?fields_desc.*?\].*?\]/class L2CAP_ConfResp(Packet):\n    name = "L2CAP Conf Resp"\n    fields_desc = [ LEShortField("scid",0),\n                    LEShortField("flags",0),\n                    LEShortField("result",0),\n                    ByteField("type0",0),\n                    ByteField("length0",0),\n                    LEShortField("option0",0),\n                    ByteField("type1",0),\n                    ByteField("length1",0),\n                    LEShortField("option1",0),\n                    ByteField("type2",0),\n                    ByteField("length2",0),\n                    LEShortField("option2",0),\n                    ByteField("type3",0),\n                    ByteField("length3",0),\n                    LEShortField("option3",0),\n                    ByteField("type4",0),\n                    ByteField("length4",0),\n                    LEShortField("option4",0),\n                    ByteField("type5",0),\n                    ByteField("length5",0),\n                    LEShortField("option5",0),\n                    ByteField("type6",0),\n                    ByteField("length6",0),\n                    LEShortField("option6",0),\n                    ByteField("type7",0),\n                    ByteField("length7",0),\n                    LEShortField("option7",0),\n                    ByteField("type8",0),\n                    ByteField("length8",0),\n                    LEShortField("option8",0),\n         ion6",0),\n                    ByteField("type7",0),\n                    ByteField("length7",0),\n                    LEShortField("option7",0),\n                    ByteField("type8",0),\n                    ByteField("length8",0),\n                    LEShortField("option8",0),\n                    ByteField("type9",0),\n                    ByteField("length9",0),\n                    LEShortField("option9",0),\n                    ByteField("type10",0),\n                    ByteField("length10",0),\n                    LEShortField("option10",0),\n                    ByteField("type11",0),\n                    ByteField("length11",0),\n                    LEShortField("option11",0),\n                    ByteField("type12",0),\n                    ByteField("length12",0),\n                    LEShortField("option12",0),\n                    ByteField("type13",0),\n                    ByteField("length13",0),\n                    LEShortField("option13",0),\n                    ByteField("type14",0),\n                    ByteField("length14",0),\n                    LEShortField("option14",0),\n                    ByteField("type15",0),\n                    ByteField("length15",0),\n                    LEShortField("option15",0),\n                    ByteField("type16",0),\n                    ByteField("length16",0),\n                    LEShortField("option16",0),\n                    ByteField("type17",0),\n                    ByteField("length17",0),\n                    LEShortField("option17",0),\n                    ByteField("type18",0),\n                    ByteField("length18",0),\n                    LEShortField("option18",0),\n                    ByteField("type19",0),\n                    ByteField("length19",0),\n                    LEShortField("option19",0),\n                    ByteField("type20",0),\n                    ByteField("length20",0),\n                    LEShortField("option20",0),\n                    ByteField("type21",0),\n                    ByteField("length21",0),\n                    LEShortField("option21",0),\n                    ByteField("type22",0),\n                    ByteField("length22",0),\n                    LEShortField("option22",0),\n                    ByteField("type23",0),\n                    ByteField("length23",0),\n                    LEShortField("option23",0),\n                    ByteField("type24",0),\n                    ByteField("length24",0),\n                    LEShortField("option24",0),\n                    ByteField("type25",0),\n                    ByteField("length25",0),\n                    LEShortField("option25",0),\n                    ByteField("type26",0),\n                    ByteField("length26",0),\n                    LEShortField("option26",0),\n                    ByteField("type27",0),\n                    ByteField("length27",0),\n                    LEShortField("option27",0),\n                    ByteField("type28",0),\n                    ByteField("length28",0),\n                    LEShortField("option28",0),\n                    ByteField("type29",0),\n                    ByteField("length29",0),\n                    LEShortField("option29",0),\n                    ByteField("type30",0),\n                    ByteField("length30",0),\n                    LEShortField("option30",0),\n                    ByteField("type31",0),\n                    ByteField("length31",0),\n                    LEShortField("option31",0),\n                    ByteField("type32",0),\n                    ByteField("length32",0),\n                    LEShortField("option32",0),\n                    ByteField("type33",0),\n                    ByteField("length33",0),\n                    LEShortField("option33",0),\n                    ByteField("type34",0),\n                    ByteField("length34",0),\n                    LEShortField("option34",0),\n                    ByteField("type35",0),\n                    ByteField("length35",0),\n                    LEShortField("option35",0),\n                    ByteField("type36",0),\n                    ByteField("length36",0),\n                    LEShortField("option36",0),\n                    ByteField("type37",0),\n                    ByteField("length37",0),\n                    LEShortField("option37",0),\n                    ByteField("type38",0),\n                    ByteField("length38",0),\n                    LEShortField("option38",0),\n                    ByteField("type39",0),\n                    ByteField("length39",0),\n                    LEShortField("option39",0),\n                    ByteField("type40",0),\n                    ByteField("length40",0),\n                    LEShortField("option40",0),\n                    ByteField("type41",0),\n                    ByteField("length41",0),\n                    LEShortField("option41",0),\n                    ByteField("type42",0),\n                    ByteField("length42",0),\n                    LEShortField("option42",0),\n                    ByteField("type43",0),\n                    ByteField("length43",0),\n                    LEShortField("option43",0),\n                    ByteField("type44",0),\n                    ByteField("length44",0),\n                    LEShortField("option44",0),\n                    ByteField("type45",0),\n                    ByteField("length45",0),\n                    LEShortField("option45",0),\n                    ByteField("type46",0),\n                    ByteField("length46",0),\n                    LEShortField("option46",0),\n                    ByteField("type47",0),\n                    ByteField("length47",0),\n                    LEShortField("option47",0),\n                    ByteField("type48",0),\n                    ByteField("length48",0),\n                    LEShortField("option48",0),\n                    ByteField("type49",0),\n                    ByteField("length49",0),\n                    LEShortField("option49",0),\n                    ByteField("type50",0),\n                    ByteField("length50",0),\n                    LEShortField("option50",0),\n                    ByteField("type51",0),\n                    ByteField("length51",0),\n                    LEShortField("option51",0),\n                    ByteField("type52",0),\n                    ByteField("length52",0),\n                    LEShortField("option52",0),\n                    ByteField("type53",0),\n                    ByteField("length53",0),\n                    LEShortField("option53",0),\n                    ByteField("type54",0),\n                    ByteField("length54",0),\n                    LEShortField("option54",0),\n                    ByteField("type55",0),\n                    ByteField("length55",0),\n                    LEShortField("option55",0),\n                    ByteField("type56",0),\n                    ByteField("length56",0),\n                    LEShortField("option56",0),\n                    ByteField("type57",0),\n                    ByteField("length57",0),\n                    LEShortField("option57",0),\n                    ByteField("type58",0),\n                    ByteField("length58",0),\n                    LEShortField("option58",0),\n                    ByteField("type59",0),\n                    ByteField("length59",0),\n                    LEShortField("option59",0),\n                    ByteField("type60",0),\n                    ByteField("length60",0),\n                    LEShortField("option60",0),\n                    ByteField("type61",0),\n                    ByteField("length61",0),\n                    LEShortField("option61",0),\n                    ByteField("type62",0),\n                    ByteField("length62",0),\n                    LEShortField("option62",0),\n                    ByteField("type63",0),\n                    ByteField("length63",0),\n                    LEShortField("option63",0),\n                    ByteField("type64",0),\n                    ByteField("length64",0),\n                    LEShortField("option64",0),\n                    ByteField("type65",0),\n                    ByteField("length65",0),\n                    LEShortField("option65",0),\n                    ByteField("type66",0),\n                    ByteField("length66",0),\n                    LEShortField("option66",0),\n                    ByteField("type67",0),\n                    ByteField("length67",0),\n                    LEShortField("option67",0),\n                    ByteField("type68",0),\n                    ByteField("length68",0),\n                    LEShortField("option68",0),\n                    ByteField("type69",0),\n                    ByteField("length69",0),\n                    LEShortField("option69",0)]\n/s' "$FILE_PATH"

  # create wrapper script (just copy it)
tee /usr/local/bin/bluekit > /dev/null << 'EOF'
#!/bin/bash
VENV_PATH="/usr/share/BlueToolkit/.venv"

# Check if the virtual environment exists
if [ ! -d "$VENV_PATH" ]; then
    echo "Virtual environment not found at $VENV_PATH"
    exit 1
fi

# Activate virtual environment
source "$VENV_PATH/bin/activate"

# Call the venv entry point directly so this wrapper cannot resolve itself.
exec "$VENV_PATH/bin/bluekit" "$@"
EOF

chmod +x /usr/local/bin/bluekit

else
  read -p "BlueToolkit is already installed. Do you want to install additional components? (yes/no) [no]: " user_response
  user_response=$(echo "$user_response" | tr '[:upper:]' '[:lower:]') # Convert to lowercase

  if [ "$user_response" = "n" ] || [ "$user_response" = "no" ] || [ "$user_response" = "" ]; then
    echo "Skipping additional components installation."
    exit 0
  fi
fi

# Optional installation of Bluetooth Assistant
while true; do
    read -p "Do you want to install the Bluetooth Assistant apk? It requires a connected android phone with usb debug. (yes/no) [no]: " user_response
    user_response=$(echo "$user_response" | tr '[:upper:]' '[:lower:]') # Convert to lowercase

    case "$user_response" in
        y|yes)
            echo "Installing Bluetooth Assistant..."
            # should call adb to install an apk on the Nexus 5 phone or another one 
            /usr/share/BlueToolkit/modules/BluetoothAssistant/install.sh
            echo "Done."
          break 
            ;;
        n|no|"") # Default to 'no' if user says no or presses Enter
            echo "Skipping installation of Bluetooth Assistant."
            break # Exit the loop
            ;;
        *)
            echo "Invalid input. Please enter 'yes', 'no', or just press Enter for 'no'."
            ;;
    esac
done


# Optional braktooth installation
while true; do
  read -p "Do you want to install Braktooth? It requires the ESP32 board to be connected. (yes/no) [no]: " user_response
  user_response=$(echo "$user_response" | tr '[:upper:]' '[:lower:]') # Convert to lowercase
  case "$user_response" in
    y|yes)
      echo "Installing Braktooth"
      # Requirements
      # apt-get install libpulse0 qtbase5-dev qtchooser qt5-qmake qtbase5-dev-tools libc-ares-dev
      # The libssl1.1 .deb is Ubuntu/Debian-specific; Arch-based systems already
      # ship a compatible OpenSSL and the Braktooth requirements script installs
      # the remaining build dependencies itself.
      if [ "$DISTRO_FAMILY" = "debian" ]; then
        wget -O /tmp/libssl1.1_1.1.1f-1ubuntu2_amd64.deb https://archive.ubuntu.com/ubuntu/pool/main/o/openssl/libssl1.1_1.1.1f-1ubuntu2_amd64.deb
        dpkg -i /tmp/libssl1.1_1.1.1f-1ubuntu2_amd64.deb
        rm -f /tmp/libssl1.1_1.1.1f-1ubuntu2_amd64.deb
      fi
      install_group "Braktooth build dependencies" "${PKG_BRAKTOOTH[@]}"
      #### Installing braktooth


      mkdir -p $TOOLS_DIR/braktooth
      # We use release 1.0.1 for the tool since 1.2.0 does not completely work in 22.04
      wget -O $TOOLS_DIR/release.zip https://github.com/Matheus-Garbelini/braktooth_esp32_bluetooth_classic_attacks/releases/download/v1.0.1/release.zip
      unzip -q $TOOLS_DIR/release.zip -d $TOOLS_DIR/braktooth
      rm -f $TOOLS_DIR/release.zip $TOOLS_DIR/braktooth/esp32driver.zip
      
      # We use 1.2.0 for the ESP32 Firmware as 1.0.1 does not work in 22.04
      wget -O $TOOLS_DIR/braktooth/esp32driver.zip https://github.com/Matheus-Garbelini/braktooth_esp32_bluetooth_classic_attacks/releases/download/v1.2.0/esp32driver.zip
      # wget -O $TOOLS_DIR/braktooth/wdissector.tar.zst https://github.com/Matheus-Garbelini/braktooth_esp32_bluetooth_classic_attacks/releases/download/v1.2.0/wdissector_x86_64.tar.zst

      unzip -q $TOOLS_DIR/braktooth/esp32driver.zip -d $TOOLS_DIR/braktooth
      rm -f $TOOLS_DIR/braktooth/esp32driver.zip
      #### Cannot install it as there might be no Braktooth connected to the machine

      # ESP firmware
      # python3 $TOOLS_DIR/braktooth/release/firmware.py flash /dev/ttyUSB1

      tar -I zstd -xf $TOOLS_DIR/braktooth/wdissector.tar.zst -C $TOOLS_DIR/braktooth/
      rm -f $TOOLS_DIR/braktooth/wdissector.tar.zst
      sed -i 's/qt5-default//g' $TOOLS_DIR/braktooth/wdissector/requirements.sh

      chmod +x $TOOLS_DIR/braktooth/wdissector/requirements.sh
      $TOOLS_DIR/braktooth/wdissector/requirements.sh
      
      echo "Done."
    break 
      ;;
    n|no|"") # Default to 'no' if user says no or presses Enter
      echo "Skipping installation of Braktooth."
      break # Exit the loop
      ;;
    *)
      echo "Invalid input. Please enter 'yes', 'no', or just press Enter for 'no'."
      ;;
  esac
done

  # Enforce user permissions for all files
chown -R $SUDO_USER:$SUDO_USER /usr/share/BlueToolkit
