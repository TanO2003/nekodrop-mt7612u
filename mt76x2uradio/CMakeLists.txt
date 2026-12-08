cmake_minimum_required(VERSION 3.15)
project(nekodrop_radio_mt76x2u CXX C)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# vcpkg toolchain must be set before project() in the usual flow; this file is
# driven from the command line with -DCMAKE_TOOLCHAIN_FILE too, so the env
# fallback mirrors devourer's own CMakeLists.
if(WIN32 AND NOT "$ENV{VCPKG_ROOT}" STREQUAL "")
    set(CMAKE_TOOLCHAIN_FILE "$ENV{VCPKG_ROOT}/scripts/buildsystems/vcpkg.cmake")
endif()

find_package(PkgConfig REQUIRED)
pkg_check_modules(libusb REQUIRED IMPORTED_TARGET libusb-1.0)

# One chip family: MT7612U only. Never compile a Realtek or PCIe backend.
foreach(chip JAGUAR1 8814 JAGUAR2_8822B JAGUAR2_8821C JAGUAR3_8822C JAGUAR3_8822E
             8733B KESTREL_8852B KESTREL_8852C)
    set(DEVOURER_${chip} OFF CACHE BOOL "" FORCE)
endforeach()
set(DEVOURER_MT7612U ON CACHE BOOL "" FORCE)
set(DEVOURER_PCIE OFF CACHE BOOL "" FORCE)

# The locked, patched devourer build copy (OpenIPC devourer @ the DropBridge
# pin + devourer-airbridge.patch), prepared by scripts\prepare-devourer.ps1.
set(MT76X2U_DEVOURER_SOURCE "${CMAKE_SOURCE_DIR}/third_party/devourer-mt76x2u"
    CACHE PATH "Locked devourer build copy with the MT7612U backend")
if(NOT EXISTS "${MT76X2U_DEVOURER_SOURCE}/src/mt7612u/Mt7612uRadio.cpp")
    message(FATAL_ERROR "Run scripts\\prepare-devourer.ps1 before building the MT76x2U radio")
endif()
add_subdirectory("${MT76X2U_DEVOURER_SOURCE}" devourer EXCLUDE_FROM_ALL)

add_executable(nekodrop-radio-mt76x2u
    src/main.cpp
    src/pipe_link.h
    src/radio_link.h
    src/mt7612u_profile.h
    src/bssid_filter.h
    src/peer_telemetry.h)
target_link_libraries(nekodrop-radio-mt76x2u PRIVATE devourer PkgConfig::libusb ws2_32)
target_compile_features(nekodrop-radio-mt76x2u PRIVATE cxx_std_20)
if(MSVC)
    target_compile_options(nekodrop-radio-mt76x2u PRIVATE /W4)
    target_compile_definitions(nekodrop-radio-mt76x2u PRIVATE _CRT_SECURE_NO_WARNINGS)
    # devourer's headers carry non-ASCII comments; not a code issue.
    target_compile_options(nekodrop-radio-mt76x2u PRIVATE /wd4819)
endif()

enable_testing()
# Offline unit tests ported from DropBridge: radiotap/TX framing + peer telemetry.
add_executable(mt7612u_profile_test tests/mt7612u_profile_test.cpp)
target_include_directories(mt7612u_profile_test PRIVATE src)
add_test(NAME mt7612u_profile COMMAND mt7612u_profile_test)

add_executable(bssid_filter_test tests/bssid_filter_test.cpp)
target_include_directories(bssid_filter_test PRIVATE src)
add_test(NAME bssid_filter COMMAND bssid_filter_test)

add_executable(peer_telemetry_test tests/peer_telemetry_test.cpp)
target_include_directories(peer_telemetry_test PRIVATE src "${MT76X2U_DEVOURER_SOURCE}/src")
add_test(NAME peer_telemetry COMMAND peer_telemetry_test)
