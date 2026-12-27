# The library and all SwiftPM caches live in the CMake build tree. SwiftPM
# tracks the manifest and its mixed Swift/Objective-C targets incrementally.
set(_swift_dir "${CMAKE_BINARY_DIR}/swift-bridge")
set(_swift_target arm64-apple-macosx15.0)
set(_swift_config release)
if(CMAKE_BUILD_TYPE STREQUAL "Debug")
    set(_swift_config debug)
endif()
set(_swift_build xcrun --sdk macosx swift build
        --package-path "${CMAKE_SOURCE_DIR}/src/platform/macos/bridge"
        --scratch-path "${_swift_dir}/build" --cache-path "${_swift_dir}/cache"
        --security-path "${_swift_dir}/security" --config-path "${_swift_dir}/config"
        --manifest-cache local --triple "${_swift_target}" --configuration "${_swift_config}")
execute_process(COMMAND ${_swift_build} --show-bin-path OUTPUT_VARIABLE _swift_bin
        OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
set(_swift_archive "${_swift_bin}/libSunshineBridge.a")
add_custom_target(build-sunshine-bridge
        COMMAND ${_swift_build} --product SunshineBridge
        BYPRODUCTS "${_swift_archive}" VERBATIM)
add_library(sunshine_bridge INTERFACE)
add_dependencies(sunshine_bridge build-sunshine-bridge)

# The C++ driver links the final image; give it the active Swift toolchain's
# autolink libraries and the macOS runtime location used by dyld.
execute_process(COMMAND xcrun --sdk macosx swiftc -print-target-info -target "${_swift_target}"
        OUTPUT_VARIABLE _swift_info COMMAND_ERROR_IS_FATAL ANY)
string(JSON _swift_resource_dir GET "${_swift_info}" paths runtimeResourcePath)
execute_process(COMMAND xcrun --sdk macosx --show-sdk-path OUTPUT_VARIABLE _swift_sdk
        OUTPUT_STRIP_TRAILING_WHITESPACE COMMAND_ERROR_IS_FATAL ANY)
target_compile_definitions(sunshine_bridge INTERFACE SUNSHINE_MACOS_BRIDGE=1)
target_link_directories(sunshine_bridge INTERFACE "${_swift_resource_dir}/macosx" "${_swift_sdk}/usr/lib/swift")
target_link_options(sunshine_bridge INTERFACE LINKER:-rpath,/usr/lib/swift)
target_link_libraries(sunshine_bridge INTERFACE "${_swift_archive}"
        "-framework ColorSync" "-framework ServiceManagement" "-framework AppKit"
        "-framework Security" "-framework ApplicationServices")
