if(NOT IOS_ENABLE_MOLTENVK)
  message(FATAL_ERROR "Integration fixture requires real static MoltenVK")
endif()
set(DXVK_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../android/app/jni/dxvk")
target_compile_definitions(SDL2-static PRIVATE SKYRIM_IOS_STATIC_VULKAN=1)
file(GLOB runtime_c CONFIGURE_DEPENDS "${RUNTIME}/*.c")
file(GLOB runtime_cpp CONFIGURE_DEPENDS "${RUNTIME}/*.cpp")
add_executable(SkyrimIOSIntegration MACOSX_BUNDLE tests/integration_fixture.c tests/integration_main.cpp tests/graphics_documents.m tests/integration_vulkan.c src/audio_state.c src/audio_pcm.c ${runtime_c} ${runtime_cpp})
target_include_directories(SkyrimIOSIntegration PRIVATE "${RUNTIME}" "${SDL_ROOT}/../sdlinc" "${DXVK_ROOT}/include/native/directx" "${DXVK_ROOT}/include/native/windows" "${DXVK_ROOT}/include/native" "${MOLTENVK_INCLUDE}")
target_compile_definitions(SkyrimIOSIntegration PRIVATE SKYRIM_IOS SKYRIM_IOS_GAME GAME_SKYRIM DXVK_NATIVE LB_STRICT_ORDER)
if(IOS_REGISTRY_FIXTURE)
  target_compile_definitions(SkyrimIOSIntegration PRIVATE IOS_REGISTRY_FIXTURE=1)
endif()
target_compile_options(SkyrimIOSIntegration PRIVATE -O1 -fno-strict-aliasing -fwrapv -fsigned-char)
set_target_properties(SkyrimIOSIntegration PROPERTIES C_STANDARD 11 C_EXTENSIONS ON CXX_STANDARD 17 CXX_STANDARD_REQUIRED YES MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/IntegrationInfo.plist" XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "org.skyrimport.ios.integration" XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2" XCODE_ATTRIBUTE_DEAD_CODE_STRIPPING NO)
target_link_libraries(SkyrimIOSIntegration PRIVATE SDL2::SDL2main SDL2::SDL2-static dxvk_d3d9 "${MOLTENVK_LIBRARY}" c++ ${UIKIT} ${FOUNDATION} ${METAL} ${QUARTZCORE} ${AVFOUNDATION} ${GAMECONTROLLER})
foreach(framework CoreGraphics IOSurface)
  find_library(INTEGRATION_${framework} ${framework} REQUIRED)
  target_link_libraries(SkyrimIOSIntegration PRIVATE "${INTEGRATION_${framework}}")
endforeach()
set_target_properties(SkyrimIOS PROPERTIES EXCLUDE_FROM_ALL TRUE)

# Exercise the real game startup glue with a fail-closed synthetic manifest.
# Never enter the actual game runtime, even if somebody supplies files.
add_executable(SkyrimIOSStartupFixture MACOSX_BUNDLE
  src/game_boot.m src/game_data.m src/audio_session.m src/audio_state.c src/audio_pcm.c src/perf_monitor.m
  tests/integration_fixture.c ${runtime_c} ${runtime_cpp})
target_include_directories(SkyrimIOSStartupFixture PRIVATE "${RUNTIME}" "${SDL_ROOT}/../sdlinc"
  "${DXVK_ROOT}/include/native/directx" "${DXVK_ROOT}/include/native/windows"
  "${DXVK_ROOT}/include/native" "${MOLTENVK_INCLUDE}" "${CMAKE_CURRENT_SOURCE_DIR}/tests/startup_manifest")
target_compile_definitions(SkyrimIOSStartupFixture PRIVATE SKYRIM_IOS SKYRIM_IOS_GAME GAME_SKYRIM DXVK_NATIVE LB_STRICT_ORDER IOS_STARTUP_FIXTURE)
target_compile_options(SkyrimIOSStartupFixture PRIVATE -O1 -fno-strict-aliasing -fwrapv -fsigned-char)
set_target_properties(SkyrimIOSStartupFixture PROPERTIES C_STANDARD 11 C_EXTENSIONS ON
  CXX_STANDARD 17 CXX_STANDARD_REQUIRED YES
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/StartupInfo.plist"
  XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC YES
  XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "org.skyrimport.ios.startupfixture"
  XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
  XCODE_ATTRIBUTE_DEAD_CODE_STRIPPING NO
  XCODE_ATTRIBUTE_MARKETING_VERSION "0.9.2"
  XCODE_ATTRIBUTE_CURRENT_PROJECT_VERSION 11)
target_link_libraries(SkyrimIOSStartupFixture PRIVATE SDL2::SDL2main SDL2::SDL2-static dxvk_d3d9
  "${MOLTENVK_LIBRARY}" c++ ${UIKIT} ${FOUNDATION} ${METAL} ${QUARTZCORE}
  ${AVFOUNDATION} ${GAMECONTROLLER} ${INTEGRATION_CoreGraphics} ${INTEGRATION_IOSurface})
