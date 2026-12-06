# Private, opt-in build of the actual upstream game runtime, not a release.
if(NOT IOS_ENABLE_MOLTENVK)
  message(FATAL_ERROR "Game target requires static MoltenVK")
endif()
find_package(Python3 REQUIRED COMPONENTS Interpreter)
if(IOS_NATIVE_COMPILE_FIXTURE)
  # Fixed build-local paths; never consume user-supplied game data in CI.
  set(fixture_root "${CMAKE_CURRENT_BINARY_DIR}/native-fixture")
  execute_process(COMMAND "${Python3_EXECUTABLE}"
    "${CMAKE_CURRENT_SOURCE_DIR}/tests/create_native_fixture.py" "${fixture_root}"
    RESULT_VARIABLE fixture_result)
  if(NOT fixture_result EQUAL 0)
    message(FATAL_ERROR "Could not create independent synthetic module fixture")
  endif()
  set(IOS_GEN_DIR "${fixture_root}/gen")
  set(IOS_GAME_DIR "${fixture_root}/game")
  set(IOS_INPUT_RECORD "${fixture_root}/inputs.json")
  set(game_target SkyrimIOSNativeCompileFixture)
  set(game_plist "${CMAKE_CURRENT_SOURCE_DIR}/NativeCompileInfo.plist")
  set(game_bundle_id "org.skyrimport.ios.nativefixture")
else()
  if(NOT IOS_AUTHORIZED_GAME_INPUTS)
    message(FATAL_ERROR "Confirm rights to use upstream runtime and local game-derived inputs")
  endif()
  set(IOS_GEN_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../gen" CACHE PATH "Local generated source")
  set(IOS_GAME_DIR "" CACHE PATH "Matching authorized local game input directory")
  set(IOS_INPUT_RECORD "" CACHE FILEPATH "Local developer-attested input snapshot")
  set(game_target SkyrimIOSGame)
  set(game_plist "${CMAKE_CURRENT_SOURCE_DIR}/GameInfo.plist")
  set(game_bundle_id "org.skyrimport.ios")
endif()
if(NOT EXISTS "${IOS_INPUT_RECORD}")
  message(FATAL_ERROR "Record and review authorized matching input files before building")
endif()
set(manifest "${CMAKE_CURRENT_BINARY_DIR}/private/game_manifest.h")
execute_process(COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/tools/game_manifest.py"
  --game-dir "${IOS_GAME_DIR}" --gen-dir "${IOS_GEN_DIR}" --record "${IOS_INPUT_RECORD}" --out "${manifest}"
  RESULT_VARIABLE preflight)
if(NOT preflight EQUAL 0)
  message(FATAL_ERROR "Local game source and input preflight failed")
endif()
# Always reverify the recorded source set before compiling, not just at configure.
add_custom_target(ios_game_preflight
  COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/tools/game_manifest.py"
    --game-dir "${IOS_GAME_DIR}" --gen-dir "${IOS_GEN_DIR}" --record "${IOS_INPUT_RECORD}" --out "${manifest}"
  VERBATIM)
set(DXVK_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../android/app/jni/dxvk")
if(NOT TARGET dxvk_d3d9)
  add_subdirectory("${DXVK_ROOT}" "${CMAKE_CURRENT_BINARY_DIR}/dxvk" EXCLUDE_FROM_ALL)
endif()
# SDL's UIKit Vulkan loader uses a direct symbol when MoltenVK is statically linked.
target_compile_definitions(SDL2-static PRIVATE SKYRIM_IOS_STATIC_VULKAN=1)
file(GLOB gen_sources CONFIGURE_DEPENDS "${IOS_GEN_DIR}/*.c")
add_library(ios_lifted OBJECT ${gen_sources})
add_dependencies(ios_lifted ios_game_preflight)
target_include_directories(ios_lifted PRIVATE "${RUNTIME}" "${IOS_GEN_DIR}")
target_compile_definitions(ios_lifted PRIVATE GAME_SKYRIM LB_STRICT_ORDER SKYRIM_IOS)
target_compile_options(ios_lifted PRIVATE -O1 -g0 -fno-strict-aliasing -fwrapv -fsigned-char -w)
set_target_properties(ios_lifted PROPERTIES C_STANDARD 11 C_EXTENSIONS ON)
file(GLOB runtime_c CONFIGURE_DEPENDS "${RUNTIME}/*.c")
file(GLOB runtime_cpp CONFIGURE_DEPENDS "${RUNTIME}/*.cpp")
add_executable(${game_target} MACOSX_BUNDLE src/game_boot.m src/game_data.m
  src/audio_session.m src/audio_state.c src/audio_pcm.c src/perf_monitor.m
  ${runtime_c} ${runtime_cpp} $<TARGET_OBJECTS:ios_lifted>)
add_dependencies(${game_target} ios_game_preflight)
if(IOS_NATIVE_COMPILE_FIXTURE)
  target_compile_definitions(${game_target} PRIVATE IOS_STARTUP_FIXTURE)
  set_target_properties(${game_target} PROPERTIES XCODE_ATTRIBUTE_DEAD_CODE_STRIPPING NO)
endif()
target_include_directories(${game_target} PRIVATE "${RUNTIME}" "${IOS_GEN_DIR}"
  "${CMAKE_CURRENT_BINARY_DIR}/private" "${SDL_ROOT}/../sdlinc"
  "${DXVK_ROOT}/include/native/directx" "${DXVK_ROOT}/include/native/windows"
  "${DXVK_ROOT}/include/native" "${MOLTENVK_INCLUDE}")
target_compile_definitions(${game_target} PRIVATE GAME_SKYRIM SKYRIM_IOS SKYRIM_IOS_GAME DXVK_NATIVE LB_STRICT_ORDER)
target_compile_options(${game_target} PRIVATE -O2 -fno-strict-aliasing -fwrapv -fsigned-char)
set_target_properties(${game_target} PROPERTIES C_STANDARD 11 C_EXTENSIONS ON CXX_STANDARD 17 CXX_STANDARD_REQUIRED YES
  MACOSX_BUNDLE_INFO_PLIST "${game_plist}"
  XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC YES
  XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
  XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "${game_bundle_id}"
  XCODE_ATTRIBUTE_MARKETING_VERSION "0.9.8"
  XCODE_ATTRIBUTE_CURRENT_PROJECT_VERSION 17)
target_link_libraries(${game_target} PRIVATE SDL2::SDL2main SDL2::SDL2-static dxvk_d3d9
  "${MOLTENVK_LIBRARY}" c++ ${UIKIT} ${FOUNDATION} ${METAL} ${QUARTZCORE}
  ${AVFOUNDATION} ${GAMECONTROLLER})
foreach(framework CoreGraphics IOSurface)
  find_library(GAME_${framework} ${framework} REQUIRED)
  target_link_libraries(${game_target} PRIVATE "${GAME_${framework}}")
endforeach()
