#!/bin/bash

PLATFORMS=()
while getopts "p:" o; do
    case "$o" in
        p)
            PLATFORMS+=(${OPTARG})
            ;;
    esac
done

if [ $OPTIND -eq 1 ]; then
    PLATFORMS+=("opencr1")
    PLATFORMS+=("teensy4")
    PLATFORMS+=("teensy32")
    PLATFORMS+=("teensy35")
    PLATFORMS+=("teensy36")
    PLATFORMS+=("cortex_m0")
    PLATFORMS+=("cortex_m3")
    PLATFORMS+=("cortex_m4")
    # PLATFORMS+=("portenta-m4")
    PLATFORMS+=("portenta-m7")
    PLATFORMS+=("kakutef7-m7")
    PLATFORMS+=("esp32")
fi

shift $((OPTIND-1))

# Keep the network-manifest workaround scoped to ESP32-C3 builds only.
ESP32C3_BUILD=0
for selected_platform in "${PLATFORMS[@]}"; do
    case "$selected_platform" in
        esp32c3|esp32c3_unbloated|esp32c3_lidar)
            ESP32C3_BUILD=1
            ;;
    esac
done

######## Init ########

apt update

cd /uros_ws

source /opt/ros/$ROS_DISTRO/setup.bash
source install/local_setup.bash

# micro_ros_setup's Humble create_ws.sh pipes an unverified curl response
# directly into yaml_filter.py. A transient/truncated HTTP response then
# aborts PyYAML and leaves no firmware workspace. For C3 builds, fetch a
# pinned Humble ros2.repos snapshot, validate it, and make create_ws.sh use
# that local file. Other board builds retain the upstream default path.
if [[ "$ESP32C3_BUILD" == "1" ]]; then
    ROS2_REPOS_FILE=/tmp/micro_ros_arduino_humble_ros2.repos
    ROS2_REPOS_URL=https://raw.githubusercontent.com/ros2/ros2/580fd2bbcdd94a1c59d3ab8be5770ea4abe74e6d/ros2.repos

    if ! curl --fail --location --silent --show-error \
        --retry 5 --retry-all-errors --retry-delay 2 \
        --connect-timeout 15 --max-time 90 \
        "$ROS2_REPOS_URL" -o "$ROS2_REPOS_FILE"; then
        echo "ERROR: Could not download the pinned Humble ROS 2 repository manifest." >&2
        exit 1
    fi

    if ! python3 - "$ROS2_REPOS_FILE" <<'PY'
import sys
import yaml

try:
    with open(sys.argv[1], encoding="utf-8") as manifest_file:
        manifest = yaml.safe_load(manifest_file)
except Exception as error:
    raise SystemExit(f"ERROR: Downloaded ROS 2 repository manifest is invalid YAML: {error}")

if not isinstance(manifest, dict) or not isinstance(manifest.get("repositories"), dict):
    raise SystemExit("ERROR: ROS 2 repository manifest has no top-level repositories mapping.")
PY
    then
        exit 1
    fi

    MICROROS_SETUP_PREFIX="$(ros2 pkg prefix micro_ros_setup)" || exit $?
    CREATE_WS_SCRIPT="$MICROROS_SETUP_PREFIX/lib/micro_ros_setup/create_ws.sh"
    if [[ ! -f "$CREATE_WS_SCRIPT" ]]; then
        echo "ERROR: micro_ros_setup create_ws.sh not found at: $CREATE_WS_SCRIPT" >&2
        exit 1
    fi

    if ! python3 - "$CREATE_WS_SCRIPT" <<'PY'
import sys
from pathlib import Path

script_path = Path(sys.argv[1])
script = script_path.read_text(encoding="utf-8")
old = (
    "curl -s https://raw.githubusercontent.com/ros2/ros2/humble/ros2.repos |"
    + chr(92) + "\n"
    + "    ros2 run micro_ros_setup yaml_filter.py ${PACKAGES} > ros2.repos"
)
new = (
    'ros2 run micro_ros_setup yaml_filter.py "${PACKAGES}" '
    '< "${MICROROS_ROS2_REPOS_FILE}" > ros2.repos'
)

if new in script:
    raise SystemExit(0)
if script.count(old) != 1:
    raise SystemExit(
        "ERROR: Unexpected micro_ros_setup create_ws.sh content; "
        "refusing to apply an unsafe text patch."
    )

script_path.write_text(script.replace(old, new), encoding="utf-8")
PY
    then
        exit 1
    fi

    export MICROROS_ROS2_REPOS_FILE="$ROS2_REPOS_FILE"
fi

if ! ros2 run micro_ros_setup create_firmware_ws.sh generate_lib; then
    echo "ERROR: micro_ros_setup failed while creating the generate_lib firmware workspace." >&2
    exit 1
fi

if [[ ! -d firmware/mcu_ws || ! -d firmware/dev_ws ]]; then
    echo "ERROR: micro_ros_setup returned without creating firmware/mcu_ws and firmware/dev_ws." >&2
    exit 1
fi

######## Adding extra packages ########
if ! pushd firmware/mcu_ws > /dev/null; then
    echo "ERROR: firmware/mcu_ws is missing after successful workspace creation." >&2
    exit 1
fi

    # Workaround: Copy just tf2_msgs
    if ! git clone -b humble https://github.com/ros2/geometry2; then
        echo "ERROR: Could not clone ros2/geometry2 (required for tf2_msgs)." >&2
        exit 1
    fi
    if [[ ! -d geometry2/tf2_msgs || ! -d ros2 ]]; then
        echo "ERROR: geometry2/tf2_msgs or the generated ROS 2 source directory is missing." >&2
        exit 1
    fi
    if ! cp -R geometry2/tf2_msgs ros2/tf2_msgs; then
        echo "ERROR: Could not copy tf2_msgs into the generated firmware workspace." >&2
        exit 1
    fi
    rm -rf geometry2

    # Import user-defined packages. Use mkdir -p so re-running the generator
    # does not fail solely because the directory already exists.
    mkdir -p extra_packages
    if ! pushd extra_packages > /dev/null; then
        echo "ERROR: Could not enter firmware/mcu_ws/extra_packages." >&2
        exit 1
    fi
        if [[ ! -f /project/extras/library_generation/extra_packages/extra_packages.repos ]]; then
            echo "ERROR: extra_packages.repos is missing from the library-generation inputs." >&2
            exit 1
        fi
        if ! cp -R /project/extras/library_generation/extra_packages/* .; then
            echo "ERROR: Could not copy the configured extra packages." >&2
            exit 1
        fi
        if ! vcs import --input extra_packages.repos; then
            echo "ERROR: vcs could not import the configured extra packages." >&2
            exit 1
        fi
    if ! popd > /dev/null; then
        echo "ERROR: Could not return from firmware/mcu_ws/extra_packages." >&2
        exit 1
    fi

if ! popd > /dev/null; then
    echo "ERROR: Could not return from firmware/mcu_ws." >&2
    exit 1
fi

######## Clean and source ########
# Do not pass /project/src itself to find -delete. Only remove its contents.
find /project/src/ -mindepth 1 ! -name micro_ros_arduino.h ! -name '*.c' ! -name '*.cpp' ! -name '*.c.in' -delete

######## ESP32-C3 RISC-V toolchain bootstrap ########
# ESP32-C3 is RISC-V; never use the Xtensa compiler used by esp32/esp32s3.
ensure_esp32c3_toolchain() {
    local prefix="${ESP32C3_TOOLCHAIN_PREFIX:-/uros_ws/riscv32-esp-elf/bin/riscv32-esp-elf-}"
    local compiler="${prefix}gcc"
    local machine

    if [[ -x "$compiler" && -x "${prefix}g++" ]]; then
        machine="$("$compiler" -dumpmachine)"
        if [[ "$machine" != *riscv32* ]]; then
            echo "ERROR: ESP32-C3 compiler reports '$machine', not RISC-V." >&2
            return 1
        fi
        export TOOLCHAIN_PREFIX="$prefix"
        return 0
    fi

    if [[ -n "${ESP32C3_TOOLCHAIN_PREFIX:-}" ]]; then
        echo "ERROR: ESP32C3_TOOLCHAIN_PREFIX is set, but compiler binaries are missing." >&2
        return 1
    fi

    local url
    local archive="/tmp/riscv32-esp-elf-toolchain-${BASHPID}.tar.gz"

    # Fallback for manual builds: Espressif GCC 8.4.0 (ESP-IDF 4.4 toolchain).
    case "$(uname -m)" in
        x86_64)
            url="https://github.com/espressif/crosstool-NG/releases/download/esp-2021r2-patch5/riscv32-esp-elf-gcc8_4_0-esp-2021r2-patch5-linux-amd64.tar.gz"
            ;;
        aarch64|arm64)
            url="https://github.com/espressif/crosstool-NG/releases/download/esp-2021r2-patch5/riscv32-esp-elf-gcc8_4_0-esp-2021r2-patch5-linux-arm64.tar.gz"
            ;;
        *)
            echo "ERROR: No fallback ESP32-C3 compiler for host architecture '$(uname -m)'." >&2
            return 1
            ;;
    esac

    echo "Downloading the Espressif ESP32-C3 RISC-V toolchain..."
    if ! wget -O "$archive" "$url"; then
        rm -f "$archive"
        echo "ERROR: ESP32-C3 compiler download failed." >&2
        return 1
    fi
    if ! tar -xzf "$archive" -C /uros_ws; then
        rm -f "$archive"
        echo "ERROR: ESP32-C3 compiler extraction failed." >&2
        return 1
    fi
    rm -f "$archive"

    if [[ ! -x "$compiler" || ! -x "${prefix}g++" ]]; then
        echo "ERROR: RISC-V compiler was not found at '$compiler'." >&2
        return 1
    fi

    machine="$("$compiler" -dumpmachine)"
    if [[ "$machine" != *riscv32* ]]; then
        echo "ERROR: Downloaded compiler reports '$machine', not RISC-V." >&2
        return 1
    fi

    export TOOLCHAIN_PREFIX="$prefix"
}

######## Build for OpenCR  ########
if [[ " ${PLATFORMS[@]} " =~ " opencr1 " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/gcc-arm-none-eabi-5_4-2016q2/bin/arm-none-eabi-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/opencr_toolchain.cmake /project/extras/library_generation/colcon.meta

    find firmware/build/include/ -name "*.c"  -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/cortex-m7/fpv5-sp-d16-softfp
    cp -R firmware/build/libmicroros.a /project/src/cortex-m7/fpv5-sp-d16-softfp/libmicroros.a
fi

######## Build for SAMD (e.g. Arduino Zero) ########
if [[ " ${PLATFORMS[@]} " =~ " cortex_m0 " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/gcc-arm-none-eabi-7-2017-q4-major/bin/arm-none-eabi-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/cortex_m0_toolchain.cmake /project/extras/library_generation/colcon_verylowmem.meta

    find firmware/build/include/ -name "*.c"  -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/cortex-m0plus
    cp -R firmware/build/libmicroros.a /project/src/cortex-m0plus/libmicroros.a
fi

######## Build for SAM (e.g. Arduino Due) ########
if [[ " ${PLATFORMS[@]} " =~ " cortex_m3 " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/gcc-arm-none-eabi-4_8-2014q1/bin/arm-none-eabi-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/cortex_m3_toolchain.cmake /project/extras/library_generation/colcon_lowmem.meta

    find firmware/build/include/ -name "*.c"  -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/cortex-m3
    cp -R firmware/build/libmicroros.a /project/src/cortex-m3/libmicroros.a
fi

######## Build for STM32F4 ########
if [[ " ${PLATFORMS[@]} " =~ " cortex_m4 " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/gcc-arm-none-eabi-9-2020-q2-update/bin/arm-none-eabi-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/cortex_m4_toolchain.cmake /project/extras/library_generation/colcon_lowmem.meta

    find firmware/build/include/ -name "*.c"  -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/cortex-m4
    cp -R firmware/build/libmicroros.a /project/src/cortex-m4/libmicroros.a
fi

######## Build for Teensy 3.2 ########
if [[ " ${PLATFORMS[@]} " =~ " teensy32 " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/teensy-compile/tools/arm/bin/arm-none-eabi-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/teensy32_toolchain.cmake /project/extras/library_generation/colcon_lowmem.meta

    find firmware/build/include/ -name "*.c"  -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/mk20dx256
    cp -R firmware/build/libmicroros.a /project/src/mk20dx256/libmicroros.a
fi

######## Build for Teensy 3.5 ########
if [[ " ${PLATFORMS[@]} " =~ " teensy35 " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/teensy-compile/tools/arm/bin/arm-none-eabi-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/teensy35_toolchain.cmake /project/extras/library_generation/colcon_lowmem.meta

    find firmware/build/include/ -name "*.c"  -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/mk64fx512/fpv4-sp-d16-hard
    cp -R firmware/build/libmicroros.a /project/src/mk64fx512/fpv4-sp-d16-hard/libmicroros.a
fi

######## Build for Teensy 3.6 ########
if [[ " ${PLATFORMS[@]} " =~ " teensy36 " ]]; then
    rm -rf firmware/build
    mkdir -p /project/src/mk66fx1m0/fpv4-sp-d16-hard

    # Reuse Teensy 3.5 build if possible
    if [[ " ${PLATFORMS[@]} " =~ " teensy35 " ]]; then
        ln /project/src/mk64fx512/fpv4-sp-d16-hard/libmicroros.a /project/src/mk66fx1m0/fpv4-sp-d16-hard/libmicroros.a
    else
        export TOOLCHAIN_PREFIX=/uros_ws/teensy-compile/tools/arm/bin/arm-none-eabi-
        ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/teensy35_toolchain.cmake /project/extras/library_generation/colcon_lowmem.meta

        find firmware/build/include/ -name "*.c"  -delete
        cp -R firmware/build/include/* /project/src/

        cp -R firmware/build/libmicroros.a /project/src/mk66fx1m0/fpv4-sp-d16-hard/libmicroros.a
    fi
fi

######## Build for Teensy 4 ########
if [[ " ${PLATFORMS[@]} " =~ " teensy4 " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/teensy-compile/tools/arm/bin/arm-none-eabi-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/teensy4_toolchain.cmake /project/extras/library_generation/colcon.meta

    find firmware/build/include/ -name "*.c"  -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/imxrt1062/fpv5-d16-hard
    cp -R firmware/build/libmicroros.a /project/src/imxrt1062/fpv5-d16-hard/libmicroros.a
fi

######## Build for Arduino Portenta M4 core ########
# if [[ " ${PLATFORMS[@]} " =~ " portenta-m4 " ]]; then
#     rm -rf firmware/build

#     export TOOLCHAIN_PREFIX=/uros_ws/gcc-arm-none-eabi-7-2017-q4-major/bin/arm-none-eabi-
#     ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/portenta-m4_toolchain.cmake /project/extras/library_generation/colcon.meta

#     find firmware/build/include/ -name "*.c"  -delete
#     cp -R firmware/build/include/* /project/src/

#     mkdir -p /project/src/cortex-m4/fpv4-sp-d16-softfp
#     cp -R firmware/build/libmicroros.a /project/src/cortex-m4/fpv4-sp-d16-softfp/libmicroros.a
# fi

######## Build for Arduino Portenta M7 core ########
if [[ " ${PLATFORMS[@]} " =~ " portenta-m7 " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/gcc-arm-none-eabi-7-2017-q4-major/bin/arm-none-eabi-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/portenta-m7_toolchain.cmake /project/extras/library_generation/colcon.meta

    find firmware/build/include/ -name "*.c"  -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/cortex-m7/fpv5-d16-softfp
    cp -R firmware/build/libmicroros.a /project/src/cortex-m7/fpv5-d16-softfp/libmicroros.a
fi

######## Build for Kakute F7 M7 core  ########
if [[ " ${PLATFORMS[@]} " =~ " kakutef7-m7 " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/gcc-arm-none-eabi-9-2020-q2-update/bin/arm-none-eabi-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/kakutef7-m7_toolchain.cmake /project/extras/library_generation/colcon.meta

    find firmware/build/include/ -name "*.c"  -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/cortex-m7/fpv5-sp-d16-hardfp
    cp -R firmware/build/libmicroros.a /project/src/cortex-m7/fpv5-sp-d16-hardfp/libmicroros.a
fi

######## Build for ESP32-C3 (RISC-V) ########
# Invoke with -p esp32c3, -p esp32c3_unbloated, or -p esp32c3_lidar.
# Each C3 profile writes to the same archive path; select exactly one.
ESP32C3_SELECTED=""
for selected_platform in "${PLATFORMS[@]}"; do
    case "$selected_platform" in
        esp32c3|esp32c3_unbloated|esp32c3_lidar)
            if [[ -n "$ESP32C3_SELECTED" ]]; then
                echo "ERROR: Select only one ESP32-C3 profile per invocation." >&2
                exit 2
            fi
            ESP32C3_SELECTED="$selected_platform"
            ;;
    esac
done

if [[ -n "$ESP32C3_SELECTED" ]]; then
    rm -rf firmware/build
    ensure_esp32c3_toolchain || exit $?

    case "$ESP32C3_SELECTED" in
        esp32c3)
            ESP32C3_META=/project/extras/library_generation/colcon_esp32c3.meta
            ;;
        esp32c3_unbloated)
            ESP32C3_META=/project/extras/library_generation/colcon_esp32_unbloated.meta
            ;;
        esp32c3_lidar)
            ESP32C3_META=/project/extras/library_generation/colcon_esp32c3_lidar.meta
            ;;
    esac

    # Humble rcutils/strcasecmp.c calls POSIX strcasecmp functions but
    # includes <string.h> instead of <strings.h>. GCC 15 rejects these
    # undeclared functions. Patch only this generated dependency source.
    RCUTILS_STRCASECMP_SOURCE=/uros_ws/firmware/mcu_ws/uros/rcutils/src/strcasecmp.c
    if [[ ! -f "$RCUTILS_STRCASECMP_SOURCE" ]]; then
        echo "ERROR: Expected Humble rcutils source not found: $RCUTILS_STRCASECMP_SOURCE" >&2
        exit 1
    fi
    if ! grep -q '^[[:space:]]*#include[[:space:]]*<strings.h>' "$RCUTILS_STRCASECMP_SOURCE"; then
        if ! grep -q '^[[:space:]]*#include[[:space:]]*<string.h>' "$RCUTILS_STRCASECMP_SOURCE"; then
            echo "ERROR: Could not locate <string.h> include in rcutils strcasecmp.c" >&2
            exit 1
        fi
        sed -i '/^[[:space:]]*#include[[:space:]]*<string.h>[[:space:]]*$/a #include <strings.h>' "$RCUTILS_STRCASECMP_SOURCE"
    fi

    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/esp32c3_toolchain.cmake "$ESP32C3_META" || exit $?

    # Fail the profile build rather than silently shipping a wrong MTU/history.
    if [[ "$ESP32C3_SELECTED" == "esp32c3_lidar" ]]; then
        UXR_CONFIG=firmware/build/include/uxr/client/config.h
        RMW_CONFIG=firmware/build/include/rmw_microxrcedds_c/config.h
        if ! grep -Eq '^[[:space:]]*#define UXR_CONFIG_CUSTOM_TRANSPORT_MTU[[:space:]]+1024([[:space:]]|$)' "$UXR_CONFIG"; then
            echo "ERROR: LiDAR profile did not generate a 1024-byte custom transport MTU." >&2
            exit 1
        fi
        if ! grep -Eq '^[[:space:]]*#define RMW_UXRCE_STREAM_HISTORY_INPUT[[:space:]]+2([[:space:]]|$)' "$RMW_CONFIG"; then
            echo "ERROR: LiDAR profile input stream history is not 2." >&2
            exit 1
        fi
        if ! grep -Eq '^[[:space:]]*#define RMW_UXRCE_STREAM_HISTORY_OUTPUT[[:space:]]+8([[:space:]]|$)' "$RMW_CONFIG"; then
            echo "ERROR: LiDAR profile output stream history is not 8." >&2
            exit 1
        fi
    fi

    find firmware/build/include/ -name "*.c" -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/esp32c3
    cp -R firmware/build/libmicroros.a /project/src/esp32c3/libmicroros.a
fi

######## Build for ESP32 with bounded-memory Humble profile ########
# Invoke explicitly with: library_generation.sh -p esp32_unbloated
if [[ " ${PLATFORMS[@]} " =~ " esp32_unbloated " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/xtensa-esp32-elf/bin/xtensa-esp32-elf-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/esp32_toolchain.cmake /project/extras/library_generation/colcon_esp32_unbloated.meta

    find firmware/build/include/ -name "*.c" -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/esp32
    cp -R firmware/build/libmicroros.a /project/src/esp32/libmicroros.a
fi

######## Build for ESP32  ########
if [[ " ${PLATFORMS[@]} " =~ " esp32 " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/xtensa-esp32-elf/bin/xtensa-esp32-elf-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/esp32_toolchain.cmake /project/extras/library_generation/colcon.meta

    find firmware/build/include/ -name "*.c"  -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/esp32
    cp -R firmware/build/libmicroros.a /project/src/esp32/libmicroros.a
fi

######## Build for ESP32S3  ######
if [[ " ${PLATFORMS[@]} " =~ " esp32s3 " ]]; then
    rm -rf firmware/build

    export TOOLCHAIN_PREFIX=/uros_ws/xtensa-esp32-elf/bin/xtensa-esp32-elf-
    ros2 run micro_ros_setup build_firmware.sh /project/extras/library_generation/esp32_toolchain.cmake /project/extras/library_generation/colcon.meta

    find firmware/build/include/ -name "*.c"  -delete
    cp -R firmware/build/include/* /project/src/

    mkdir -p /project/src/esp32s3
    cp -R firmware/build/libmicroros.a /project/src/esp32s3/libmicroros.a
fi

######## Fix include paths  ########
pushd firmware/mcu_ws > /dev/null
    INCLUDE_ROS2_PACKAGES=$(colcon list | awk '{print $1}' | awk -v d=" " '{s=(NR==1?s:s d)$0}END{print s}')
popd > /dev/null

apt -y install rsync
for var in ${INCLUDE_ROS2_PACKAGES}; do
    rsync -r /project/src/${var}/${var}/* /project/src/${var}/ > /dev/null 2>&1
    rm -rf /project/src/${var}/${var}/ > /dev/null 2>&1
done

######## Generate extra files ########
find firmware/mcu_ws/ros2 \( -name "*.srv" -o -name "*.msg" -o -name "*.action" \) | awk -F"/" '{print $(NF-2)"/"$NF}' > /project/available_ros2_types
find firmware/mcu_ws/extra_packages \( -name "*.srv" -o -name "*.msg" -o -name "*.action" \) | awk -F"/" '{print $(NF-2)"/"$NF}' >> /project/available_ros2_types
# sort it so that the result order is reproducible
sort -o /project/available_ros2_types /project/available_ros2_types

cd firmware
echo "" > /project/built_packages
for f in $(find $(pwd) -name .git -type d); do pushd $f > /dev/null; echo $(git config --get remote.origin.url) $(git rev-parse HEAD) >> /project/built_packages; popd > /dev/null; done;
# sort it so that the result order is reproducible
sort -o /project/built_packages /project/built_packages

######## Fix permissions ########
sudo chmod -R 777 .