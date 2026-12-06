# Private, opt-in build of the actual upstream game runtime, not a release.
if(NOT IOS_ENABLE_MOLTENVK)
  message(FATAL_ERROR "Game target requires static MoltenVK")
endif()
if(NOT IOS_AUTHORIZED_GAME_INPUTS)
  message(FATAL_ERROR "Confirm rights to use upstream runtime and local game-derived inputs")
endif()
set(IOS_GEN_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../gen" CACHE PATH "Local generated source")
set(IOS_GAME_DIR "" CACHE PATH "Matching authorized local game input directory")
set(IOS_INPUT_RECORD "" CACHE FILEPATH "Local developer-attested input snapshot")
if(NOT EXISTS "${IOS_INPUT_RECORD}")
  message(FATAL_ERROR "Record and review authorized matching input files before building")
endif()
find_package(Python3 REQUIRED COMPONENTS Interpreter)
set(manifest "${CMAKE_CURRENT_BINARY_DIR}/private/game_manifest.h")
execute_process(COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/tools/game_manifest.py"
  --game-dir "${IOS_GAME_DIR}" --gen-dir "${IOS_GEN_DIR}" --record "${IOS_INPUT_RECORD}" --out "${manifest}"
  RESULT_VARIABLE preflight)
if(NOT preflight EQUAL 0)
  message(FATAL_ERROR "Local game source and input preflight failed")
endif()
set(DXVK_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../android/app/jni/dxvk")
if(NOT TARGET dxvk_d3d9)
  add_subdirectory("${DXVK_ROOT}" "${CMAKE_CURRENT_BINARY_DIR}/dxvk" EXCLUDE_FROM_ALL)
endif()
# SDL's UIKit Vulkan loader uses a direct symbol when MoltenVK is statically linked.
target_compile_definitions(SDL2-static PRIVATE SKYRIM_IOS_STATIC_VULKAN=1)
file(GLOB gen_sources CONFIGURE_DEPENDS "${IOS_GEN_DIR}/*.c")
add_library(ios_lifted OBJECT ${gen_sources})
target_include_directories(ios_lifted PRIVATE "${RUNTIME}" "${IOS_GEN_DIR}")
target_compile_definitions(ios_lifted PRIVATE GAME_SKYRIM LB_STRICT_ORDER SKYRIM_IOS)
target_compile_options(ios_lifted PRIVATE -O1 -g0 -fno-strict-aliasing -fwrapv -fsigned-char -w)
set_target_properties(ios_lifted PROPERTIES C_STANDARD 11 C_EXTENSIONS ON)
file(GLOB runtime_c CONFIGURE_DEPENDS "${RUNTIME}/*.c")
file(GLOB runtime_cpp CONFIGURE_DEPENDS "${RUNTIME}/*.cpp")
add_executable(SkyrimIOSGame MACOSX_BUNDLE src/game_boot.m src/game_data.m
  src/audio_session.m src/audio_state.c src/audio_pcm.c src/perf_monitor.m
  ${runtime_c} ${runtime_cpp} $<TARGET_OBJECTS:ios_lifted>)
target_include_directories(SkyrimIOSGame PRIVATE "${RUNTIME}" "${IOS_GEN_DIR}"
  "${CMAKE_CURRENT_BINARY_DIR}/private" "${SDL_ROOT}/../sdlinc"
  "${DXVK_ROOT}/include/native/directx" "${DXVK_ROOT}/include/native/windows"
  "${DXVK_ROOT}/include/native" "${MOLTENVK_INCLUDE}")
target_compile_definitions(SkyrimIOSGame PRIVATE GAME_SKYRIM SKYRIM_IOS SKYRIM_IOS_GAME DXVK_NATIVE LB_STRICT_ORDER)
target_compile_options(SkyrimIOSGame PRIVATE -O2 -fno-strict-aliasing -fwrapv -fsigned-char)
set_target_properties(SkyrimIOSGame PROPERTIES C_STANDARD 11 C_EXTENSIONS ON CXX_STANDARD 17
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/GameInfo.plist"
  XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC YES
  XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
  XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "org.skyrimport.ios"
  XCODE_ATTRIBUTE_MARKETING_VERSION "0.9.3"
  XCODE_ATTRIBUTE_CURRENT_PROJECT_VERSION 12)
target_link_libraries(SkyrimIOSGame PRIVATE SDL2::SDL2main SDL2::SDL2-static dxvk_d3d9
  "${MOLTENVK_LIBRARY}" c++ ${UIKIT} ${FOUNDATION} ${METAL} ${QUARTZCORE}
  ${AVFOUNDATION} ${GAMECONTROLLER})
foreach(framework CoreGraphics IOSurface)
  find_library(GAME_${framework} ${framework} REQUIRED)
  target_link_libraries(SkyrimIOSGame PRIVATE "${GAME_${framework}}")
endforeach()
